"""Two-phone simulation of two-way mode. Mirrors lib/link_controller.dart.

Each phone has a light (flashlight or screen) and a camera that sees the OTHER phone's light,
plus a strong reflection of its own light. Run:  python3 link_sim.py
"""
import heapq
import random

from lifi_sim import Decoder, encode_bytes

# ---- packet layer (same as Dart LinkPacket) ----
DATA, ACK, NAK = 0, 1, 2
MAGIC = 0xF8  # bytes 0xF8-0xFF never appear in UTF-8 text, so link packets can't be confused with text


def packet(kind, seq, text=""):
    return [MAGIC | (kind << 1) | (seq & 1)] + list(text.encode("utf-8"))


def parse(payload):
    h = payload[0]
    if h & 0xF8 != MAGIC:
        return None
    kind = (h >> 1) & 3
    if kind > NAK:
        return None
    return kind, h & 1, bytes(payload[1:]).decode("utf-8", "replace")


PRE_DARK = 800        # ms of darkness before each transmission
TURNAROUND = 400      # ms to wait after hearing a packet before answering
MAX_ATTEMPTS = 4
YIELD = TURNAROUND + PRE_DARK + 1500  # wait after sending an ACK/NAK before our own data
BACKOFF_SLOT = 1500                  # random retry delay is 0-4 slots
CTRL_BITS = len(encode_bytes(packet(ACK, 0)))


class Sim:
    def __init__(self, seed):
        self.rnd = random.Random(seed)
        self.now = 0.0
        self.q = []
        self.n = 0

    def at(self, t, fn):
        self.n += 1
        heapq.heappush(self.q, (t, self.n, fn))
        return self.n

    def after(self, dt, fn):
        return self.at(self.now + dt, fn)

    def run(self, until):
        while self.q and self.q[0][0] <= until:
            t, _, fn = heapq.heappop(self.q)
            self.now = t
            fn()


class Msg:
    def __init__(self, text):
        self.text, self.status, self.attempts, self.seq = text, "queued", 0, 0


class Phone:
    def __init__(self, sim, name, bit_ms, fps=30, on_lat=50, off_lat=15):
        self.sim, self.name, self.bit_ms = sim, name, bit_ms
        self.fps, self.on_lat, self.off_lat = fps, on_lat, off_lat
        self.changes = []        # actual light changes (t, on)
        self.other = None
        self.corrupt = []        # (start, end) windows where this camera gets garbage
        # link state
        self.dec = Decoder(on_payload=self.on_payload, on_error=self.on_error)
        self.inbox, self.outbox, self.queue = [], [], []
        self.current = None
        self.seq = 0
        self.replies = []
        self.tx_phase = None      # None | 'listen' | 'send'
        self.tx_job = None
        self.pump_pending = None
        self.ack_timer = None
        self.last_rx = None
        self.reply_bit = bit_ms
        sim.after(sim.rnd.uniform(0, 33), self.frame)

    # ---- physics ----
    def light_frac(self, a, z):
        on, st, last = 0.0, False, a
        for t, b in self.changes:
            if t <= a:
                st = b
                continue
            if t >= z:
                break
            if st:
                on += t - last
            last, st = t, b
        if st:
            on += z - last
        return on / (z - a)

    def frame(self):
        s = self.sim
        t = s.now
        b = 40 + 150 * self.other.light_frac(t - 20, t) + 120 * self.light_frac(t - 20, t)
        b += s.rnd.gauss(0, 3)
        if any(a <= t <= z for a, z in self.corrupt):
            b = s.rnd.uniform(30, 200)
        self.add_frame(t + 15 + s.rnd.uniform(-10, 10), b)
        s.after(1000 / self.fps + s.rnd.uniform(-2, 2), self.frame)

    def set_light(self, on):
        lat = self.on_lat if on else self.off_lat
        self.changes.append((self.sim.now + self.sim.rnd.uniform(0, 20) + lat, on))

    def transmit_bits(self, bits, bit_ms, done):
        """Blink `bits` starting now (the dark listening pause has already happened)."""
        cur = False
        for i, b in enumerate(bits):
            if b != cur:
                self.sim.at(self.sim.now + i * bit_ms, lambda b=b: self.set_light(b))
                cur = b
        self.sim.after(len(bits) * bit_ms, done)

    # ---- LinkController logic ----
    def add_frame(self, t, b):
        if self.tx_phase == "send":
            return  # our own light would blind the camera
        self.dec.add_frame(t, b)
        if self.tx_phase == "listen" and (self.dec.th.level or self.dec.state != Decoder.IDLE):
            self.abort_tx()

    def busy(self):
        # The other phone is talking if we're mid-packet, or its light has been ON steadily for a while
        # (start of a preamble). Brief flickers from camera noise don't count.
        return self.dec.state != Decoder.IDLE or self.dec.th.level

    def send(self, text):
        m = Msg(text)
        self.outbox.append(m)
        self.queue.append(m)
        self.schedule_pump(0)

    def schedule_pump(self, delay):
        if self.pump_pending is None:
            self.pump_pending = True
            self.sim.after(delay, self._pump_now)

    def _pump_now(self):
        self.pump_pending = None
        self.pump()

    def pump(self):
        if self.tx_phase:
            return
        want = self.replies or (self.current and self.current.status == "resend") or (
            self.current is None and self.queue)
        if not want:
            return
        if self.busy():
            return self.schedule_pump(500)
        if self.replies:
            kind, seq = self.replies.pop(0)
            self.tx(packet(kind, seq), self.reply_bit, "ctrl")
        elif self.current and self.current.status == "resend":
            self.send_data()
        elif self.current is None and self.queue:
            self.current = self.queue.pop(0)
            self.current.seq = self.seq
            self.send_data()

    def send_data(self):
        m = self.current
        m.attempts += 1
        m.status = "sending"
        self.tx(packet(DATA, m.seq, m.text), self.bit_ms, "data")

    def tx(self, payload, bit_ms, kind):
        # Phase 1: stay dark and keep listening. If the other phone starts talking, back off.
        job = (payload, bit_ms, kind)
        self.tx_job = job
        self.tx_phase = "listen"
        self.set_light(False)
        self.sim.after(PRE_DARK, lambda: self.start_sending(job))

    def start_sending(self, job):
        if self.tx_job is not job:
            return  # aborted
        payload, bit_ms, kind = job
        self.tx_phase = "send"
        self.transmit_bits(encode_bytes(payload), bit_ms, lambda: self.after_tx(kind, bit_ms))

    def abort_tx(self):
        payload, bit_ms, kind = self.tx_job
        self.tx_job = None
        self.tx_phase = None
        if kind == "ctrl":
            p = parse(payload)
            self.replies.insert(0, (p[0], p[1]))
        elif self.current:
            self.current.attempts -= 1
            self.current.status = "resend"
        self.schedule_pump(500)

    def after_tx(self, kind, bit_ms):
        self.set_light(False)
        self.tx_phase = None
        self.tx_job = None
        self.dec.reset_all()
        if kind == "data" and self.current and self.current.status == "sending":
            self.current.status = "waiting"
            self.arm_ack_timer(CTRL_BITS * bit_ms + PRE_DARK + TURNAROUND + 3000)
            self.schedule_pump(0)
        else:
            # After answering, give the other phone the first chance to send its next message.
            self.schedule_pump(YIELD)

    def arm_ack_timer(self, ms):
        token = object()
        self.ack_timer = token
        self.sim.after(ms, lambda: self.on_ack_timeout(token))

    def on_ack_timeout(self, token):
        if self.ack_timer is not token or not self.current or self.current.status != "waiting":
            return
        if self.dec.state != Decoder.IDLE:   # something is arriving right now - give it time
            return self.arm_ack_timer(1000)
        self.retry(backoff=True)

    def retry(self, backoff):
        self.ack_timer = None
        m = self.current
        if m.attempts >= MAX_ATTEMPTS:
            m.status = "failed"
            self.current = None
            self.seq ^= 1
            return self.schedule_pump(TURNAROUND)
        m.status = "resend"
        self.schedule_pump(TURNAROUND + (self.sim.rnd.randint(0, 4) * BACKOFF_SLOT if backoff else 0))

    def on_payload(self, payload):
        if self.dec.bit:
            self.reply_bit = round(self.dec.bit / 10) * 10
        p = parse(payload)
        if p is None:  # plain text from a one-way sender
            self.inbox.append(bytes(payload).decode("utf-8", "replace"))
            return
        kind, seq, text = p
        if kind == DATA:
            dup = (self.last_rx and self.last_rx[0] == seq and self.last_rx[1] == text
                   and self.sim.now - self.last_rx[2] < 120000)
            if not dup:
                self.inbox.append(text)
            self.last_rx = (seq, text, self.sim.now)
            self.replies = [r for r in self.replies if r[0] != NAK]
            self.replies.append((ACK, seq))
            self.schedule_pump(TURNAROUND)
        elif kind == ACK:
            m = self.current
            if m and m.status in ("waiting", "sending") and seq == m.seq:
                m.status = "delivered"
                self.current = None
                self.ack_timer = None
                self.seq ^= 1
                self.schedule_pump(TURNAROUND)
        elif kind == NAK:
            if self.current and self.current.status == "waiting":
                self.retry(backoff=False)

    def on_error(self, reason):
        if self.current and self.current.status == "waiting":
            self.retry(backoff=False)          # probably a damaged ACK: just send again
        elif not self.replies:
            self.replies.append((NAK, 0))      # tell the other phone to send again
            self.schedule_pump(TURNAROUND)


def run(seed, a_msgs, b_msgs, bit=200, corrupt_p=0.0, b_delay=0, until=600000, **kw):
    sim = Sim(seed)
    a, b = Phone(sim, "A", bit, **kw), Phone(sim, "B", bit, **kw)
    a.other, b.other = b, a
    for ph in (a, b):  # random bursts of interference on each camera
        t = 0
        while t < until:
            t += sim.rnd.uniform(5000, 30000)
            if sim.rnd.random() < corrupt_p:
                ph.corrupt.append((t, t + sim.rnd.uniform(200, 1500)))
    sim.after(1500, lambda: [a.send(m) for m in a_msgs])
    sim.after(1500 + b_delay, lambda: [b.send(m) for m in b_msgs])
    sim.run(until)
    return a, b, sim


def check(a, b, a_msgs, b_msgs):
    """Everything delivered exactly once, in order, and both sides agree on the status."""
    ok = b.inbox == a_msgs and a.inbox == b_msgs
    ok &= all(m.status == "delivered" for m in a.outbox + b.outbox)
    return ok


if __name__ == "__main__":
    cases = [
        ("one message A->B", ["Hello B"], [], {}),
        ("chat back and forth", ["Hi", "How are you?"], ["Fine, नमस्ते"], {"b_delay": 30000}),
        ("both send at once (collision)", ["from A"], ["from B"], {}),
        ("150 ms bits", ["fast one", "two"], ["three"], {"bit": 150, "b_delay": 20000}),
        ("interference bursts", ["msg one", "msg two", "msg three"], ["reply"], {"corrupt_p": 0.5, "b_delay": 40000}),
        ("slow torch, 24fps", ["Hello"], ["Hi"], {"fps": 24, "on_lat": 90, "off_lat": 10, "b_delay": 25000}),
    ]
    for name, am, bm, kw in cases:
        ok = 0
        fails = []
        for seed in range(25):
            a, b, sim = run(seed, am, bm, **kw)
            if check(a, b, am, bm):
                ok += 1
            else:
                fails.append((seed, a.inbox, b.inbox, [m.status for m in a.outbox], [m.status for m in b.outbox]))
        print(f"{name:32s} {ok}/25", fails[:1] if fails else "")
