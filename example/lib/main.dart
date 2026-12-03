// material_ui needs Flutter 3.47; material.dart stays while the floor is 3.32.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:supabase_in_app_messaging/supabase_in_app_messaging.dart';

// One element of the array `iam_campaigns_for` returns. In an app it comes
// from your Supabase project; here it is inline so the example runs offline.
const campaign = {
  'id': 'summer-sale',
  'title': 'Summer sale',
  'body': 'Everything 20% off this week.',
  'buttons': [
    {'text': 'Shop now', 'action': 'url', 'url': 'myapp://store'},
    {'text': 'Not now', 'action': 'dismiss'},
  ],
};

void main() => runApp(const ExampleApp());

class ExampleApp extends StatelessWidget {
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'supabase_in_app_messaging',
      theme: ThemeData(colorSchemeSeed: Colors.teal),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatelessWidget {
  const HomePage({super.key});

  Future<void> _show(BuildContext context, String layout) async {
    final message = InAppMessage.tryParse({...campaign, 'layout': layout})!;
    final messenger = ScaffoldMessenger.of(context);
    final tapped = await showInAppMessage(
      context,
      message,
      // A real app opens it, for example with url_launcher or its router.
      onUrl: (url) =>
          messenger.showSnackBar(SnackBar(content: Text('Open $url'))),
    );
    debugPrint('Closed with: ${tapped?.text ?? 'dismissed'}');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('In-app messaging')),
      body: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
            for (final layout in InAppMessageLayout.values)
              FilledButton.tonal(
                onPressed: () => _show(context, layout.name),
                child: Text('Show a ${layout.name}'),
              ),
          ],
        ),
      ),
    );
  }
}
