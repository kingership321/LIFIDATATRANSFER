"""Python mirror of lib/lifi_protocol.dart, plus a realistic phone-camera simulation.
Used to verify the protocol before writing it in Dart."""
import random

PRE_ON, PRE_OFF = 16, 3
MIN_BIT, MAX_BIT = 40.0, 600.0


def checksum(payload):
    s = len(payload)
    for b in payload:
        s = (s + b) & 0xFF
    return s


def encode(text):
    return encode_bytes(list(text.encode("utf-8")))


def encode_bytes(payload):
    assert 0 < len(payload) <= 255
    bits = [True] * PRE_ON + [False] * PRE_OFF

    def add(b):
        bits.append(True)
        bits.extend(((b >> i) & 1) == 1 for i in range(8))
        bits.append(False)

    add(len(payload))
    for b in payload:
        add(b)
    add(checksum(payload))
    bits.append(False)
    return bits


class Threshold:
    def __init__(self, window=5000.0, min_contrast=10.0):
        self.window, self.min_contrast = window, min_contrast
        self.buf = []
        self.level = False
        self.mid = 0.0
        self.contrast = 0.0

    @property
    def has_signal(self):
        return self.contrast >= self.min_contrast

    def feed(self, t, b):
        self.buf.append((t, b))
        while self.buf and self.buf[0][0] < t - self.window:
            self.buf.pop(0)
        vals = sorted(v for _, v in self.buf)
        n = len(vals)
        # Robust contrast (5th-95th percentile) so camera noise alone never counts as a signal.
        self.contrast = vals[int(0.95 * (n - 1))] - vals[int(0.05 * (n - 1))]
        if not self.has_signal:
            self.level = False
            return False
        lo, hi = vals[0], vals[-1]
        c = hi - lo
        self.mid = (lo + hi) / 2
        h = 0.15 * c
        self.level = b > (self.mid - h) if self.level else b > (self.mid + h)
        return self.level


class Decoder:
    IDLE, PRE_OFF_S, BYTE, WAIT_START = range(4)

    def __init__(self, on_payload=None, on_error=None):
        self.messages, self.errors = [], []
        self.on_payload, self.on_error = on_payload, on_error
        self.th = Threshold()
        self.hist = []  # (t, brightness)
        self.prev_l = False
        self.bit = None
        self.reset()

    def reset_all(self):
        """Forget everything seen so far (used after this phone's own transmission)."""
        self.th = Threshold()
        self.hist = []
        self.prev_l = False
        self.reset()

    def add_frame(self, t, b):
        lv = self.th.feed(t, b)
        self.feed(t, b, lv, self.th.mid)

    def reset(self):
        self.state = self.IDLE
        self.bytes = []
        self.expected = None

    def start_byte(self, t):
        self.byte_start, self.edges = t, []
        self.state = self.BYTE

    def decode_byte(self):
        """Turn the edges seen since the start bit into 10 bit levels.
        Each edge is snapped to the nearest bit boundary, so timing errors don't accumulate."""
        levels = [True] * 10  # slot 0 = start bit (ON)
        for e, rising in self.edges:
            pos = (e - self.byte_start + (0 if rising else self.skew)) / self.bit
            idx = min(10, max(1, round(pos)))
            for j in range(idx, 10):
                levels[j] = rising
        if levels[9]:
            return self.error("framing")
        self.cur = sum(1 << i for i in range(8) if levels[i + 1])
        self.finish_byte()

    def error(self, msg):
        self.errors.append(msg)
        self.reset()
        if self.on_error:
            self.on_error(msg)

    def crossing(self, mid, rising):
        """Time the brightness last crossed `mid` in the given direction (linear interpolation)."""
        h = self.hist
        for i in range(len(h) - 1, 0, -1):
            (t0, b0), (t1, b1) = h[i - 1], h[i]
            if (rising and b0 <= mid < b1) or (not rising and b0 >= mid > b1):
                return t0 + (mid - b0) / (b1 - b0) * (t1 - t0)
        return h[-1][0]

    def run_start(self, mid, fall_t):
        """Start of the ON run that ends at fall_t: last sample before it that was below mid."""
        h = self.hist
        for i in range(len(h) - 1, 0, -1):
            (t0, b0), (t1, b1) = h[i - 1], h[i]
            if t1 <= fall_t and b0 < mid <= b1:
                return t0 + (mid - b0) / (b1 - b0) * (t1 - t0)
        return None

    def finish_byte(self):
        self.bytes.append(self.cur)
        self.last_byte_end = self.byte_start + 10 * self.bit
        if len(self.bytes) == 1:
            if self.cur == 0:
                return self.error("zero length")
            self.expected = self.cur + 2
        if len(self.bytes) == self.expected:
            payload = self.bytes[1:-1]
            if checksum(payload) == self.bytes[-1]:
                self.messages.append(bytes(payload).decode("utf-8", "replace"))
                self.reset()
                if self.on_payload:
                    self.on_payload(payload)
            else:
                self.error("checksum")
        else:
            self.state = self.WAIT_START

    def feed(self, t, b, level, mid):
        self.hist.append((t, b))
        while self.hist[0][0] < t - 12000:
            self.hist.pop(0)
        if len(self.hist) < 2:
            self.prev_l = level
            return
        pl = self.prev_l
        rising = level and not pl
        falling = pl and not level
        edge = self.crossing(mid, rising) if (rising or falling) else None

        s = self.state
        if s == self.IDLE:
            if falling:
                rs = self.run_start(mid, edge)
                if rs is not None and PRE_ON * MIN_BIT * 0.8 <= edge - rs <= PRE_ON * MAX_BIT * 1.2:
                    self.rise_t, self.fall_t = rs, edge
                    self.state = self.PRE_OFF_S
        elif s == self.PRE_OFF_S:
            if rising:
                bit = (edge - self.rise_t) / (PRE_ON + PRE_OFF)
                on_r = (self.fall_t - self.rise_t) / bit
                off_r = (edge - self.fall_t) / bit
                if MIN_BIT <= bit <= MAX_BIT and 14.5 <= on_r <= 17.5 and 2.0 <= off_r <= 4.0:
                    self.bit = bit
                    # ON runs look shorter/longer than OFF runs when the light turns on slower than it
                    # turns off (torch latency, camera exposure). Measure it on the preamble and correct.
                    skew = PRE_ON * bit - (self.fall_t - self.rise_t)
                    self.skew = max(-0.6 * bit, min(0.6 * bit, skew))
                    self.bytes, self.expected = [], None
                    self.start_byte(edge)
                else:
                    self.state = self.IDLE
            elif t - self.fall_t > (PRE_OFF + 3) * MAX_BIT:
                self.state = self.IDLE

        if self.state == self.BYTE:
            if (rising or falling) and edge > self.byte_start:
                self.edges.append((edge, rising))
            if t >= self.byte_start + 9.6 * self.bit:
                self.decode_byte()
                if self.state == self.WAIT_START and rising and edge > self.byte_start + 9 * self.bit:
                    self.start_byte(edge)
        elif self.state == self.WAIT_START and s == self.WAIT_START:
            if rising:
                self.start_byte(edge)
            elif t - self.last_byte_end > 12 * self.bit:
                self.error("lost signal")

        self.prev_l = level


def simulate(text, bit_ms, fps=30, on_lat=50, off_lat=15, cmd_jit=20, exp=20,
             noise=3.0, rx_jit=10, seed=0):
    rnd = random.Random(seed)
    bits = [False] * 5 + encode(text) + [False] * 10
    # actual light transitions
    changes, cur = [], False
    for i, b in enumerate(bits):
        if b != cur:
            t = i * bit_ms + rnd.uniform(0, cmd_jit) + (on_lat if b else off_lat)
            changes.append((t, b))
            cur = b

    def light_frac(a, z):
        on_time, state, last = 0.0, False, a
        for t, b in changes:
            if t <= a:
                state = b
                continue
            if t >= z:
                break
            if state:
                on_time += t - last
            last, state = t, b
        if state:
            on_time += z - last
        return on_time / (z - a)

    th, dec = Threshold(), Decoder()
    end = len(bits) * bit_ms
    t = 0.0
    while t < end:
        frame_t = t + rnd.uniform(-3, 3)
        b = 40 + 150 * light_frac(frame_t - exp, frame_t) + rnd.gauss(0, noise)
        rx_t = frame_t + 15 + rnd.uniform(-rx_jit, rx_jit)
        lv = th.feed(rx_t, b)
        dec.feed(rx_t, b, lv, th.mid)
        t += 1000.0 / fps
    return dec


if __name__ == "__main__":
    texts = ["Hello Li-Fi!", "नमस्ते नेपाल", "x", "\xff" * 3, "The quick brown fox 0123456789"]
    for bit in (100, 150, 200, 300):
        ok = tot = 0
        for seed in range(40):
            for txt in texts:
                d = simulate(txt, bit, seed=seed)
                tot += 1
                ok += d.messages == [txt]
        print(f"bit={bit}ms  success {ok}/{tot}")
    # harsher: 24fps, bigger latency asymmetry, more noise
    for bit in (150, 200):
        ok = sum(simulate(t, bit, fps=24, on_lat=90, off_lat=10, noise=6, rx_jit=20, seed=s).messages == [t]
                 for s in range(40) for t in texts)
        print(f"harsh bit={bit}ms success {ok}/{len(texts)*40}")
