import 'package:jaspr/server.dart';

class App extends StatelessComponent {
  const App({super.key});

  @override
  Iterable<Component> build(BuildContext context) sync* {
    yield dom.main(
      styles: const Styles(raw: {
        'background': '#080808',
        'color': '#d0d0d0',
        'font-family': 'monospace',
        'padding': '2rem',
      }),
      [
        dom.h1([const Text('Kikko Jaspr Starter')]),
        dom.p([const Text('Server-rendered Dart web application running in an isolated Guest VM.')]),
      ],
    );
  }
}

void main() {
  Jaspr.initializeApp();
  runApp(Document(
    title: 'Kikko Jaspr App',
    body: const App(),
  ));
}
