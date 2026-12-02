import 'package:flutter/material.dart';

import 'link_page.dart';
import 'receiver_page.dart';
import 'sender_page.dart';

void main() => runApp(const LiFiApp());

class LiFiApp extends StatelessWidget {
  const LiFiApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Li-Fi',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorSchemeSeed: Colors.amber, useMaterial3: true),
      darkTheme: ThemeData(
          colorSchemeSeed: Colors.amber, brightness: Brightness.dark, useMaterial3: true),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatelessWidget {
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    Widget bigButton(IconData icon, String title, String sub, Widget page) => Card(
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => page)),
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Row(
                children: [
                  Icon(icon, size: 48),
                  const SizedBox(width: 20),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title, style: Theme.of(context).textTheme.titleLarge),
                        const SizedBox(height: 4),
                        Text(sub),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

    return Scaffold(
      appBar: AppBar(title: const Text('Li-Fi: data through light')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          bigButton(Icons.flashlight_on, 'Send', 'Blink a message with the flashlight or screen',
              const SenderPage()),
          const SizedBox(height: 12),
          bigButton(Icons.camera_alt, 'Receive', 'Read the blinking light with the camera',
              const ReceiverPage()),
          const SizedBox(height: 12),
          bigButton(Icons.forum, 'Two-way chat',
              'Both phones send and receive. Every message is confirmed with light.',
              const LinkPage()),
          const SizedBox(height: 24),
          const Text(
            'No Wi-Fi, Bluetooth or internet needed. Put the phones 10–50 cm apart, '
            'point the receiver\'s camera at the sender\'s light, and dim the room for best results.',
            textAlign: TextAlign.center,
            style: TextStyle(color: Colors.grey),
          ),
        ],
      ),
    );
  }
}
