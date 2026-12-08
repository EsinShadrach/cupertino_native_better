import 'package:cupertino_native_better/cupertino_native_better.dart';
import 'package:flutter/cupertino.dart';

/// A CNTabBar with an overlay search item, as Puntrr's home bar uses it:
/// the orb is a plain button with a Flutter mark over it, and should stand
/// apart from the bar's pill.
///
/// `flutter run -t lib/detached_orb_main.dart`
void main() => runApp(const CupertinoApp(home: _Page()));

class _Page extends StatefulWidget {
  const _Page();

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  int _index = 0;
  int _taps = 0;

  @override
  Widget build(BuildContext context) {
    return CupertinoPageScaffold(
      child: Stack(
        children: [
          Center(child: Text("Tab $_index · orb tapped $_taps")),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: SafeArea(
              top: false,
              child: CNTabBar(
                items: const [
                  CNTabBarItem(label: "Matches", icon: CNSymbol("soccerball")),
                  CNTabBarItem(label: "Top Picks", icon: CNSymbol("scope")),
                  CNTabBarItem(label: "Quick Slips", icon: CNSymbol("doc.text")),
                  CNTabBarItem(label: "Stands", icon: CNSymbol("building.columns")),
                ],
                currentIndex: _index,
                onTap: (i) => setState(() => _index = i),
                searchItem: CNTabBarSearchItem(
                  label: "Pot",
                  overlay: const Icon(
                    CupertinoIcons.sparkles,
                    color: Color(0xFF0D4FF7),
                    size: 24,
                  ),
                  onTap: () => setState(() => _taps++),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
