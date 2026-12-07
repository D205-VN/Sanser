import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'theme.dart';

/// Window-based rather than device-name/orientation checks: narrow tablet
/// windows keep the phone layout; a landscape phone keeps bottom navigation.
bool wideMobileWindow(Size size) => size.width >= 840 && size.height >= 600;

const _destinations = [
  (Icons.devices_rounded, 'Máy tính'),
  (Icons.people_outline_rounded, 'Bạn bè'),
  (Icons.screen_share_outlined, 'Chia sẻ'),
  (Icons.settings_outlined, 'Cài đặt'),
  (Icons.person_outline_rounded, 'Tài khoản'),
];

class MobileWorkspace extends StatelessWidget {
  const MobileWorkspace({
    super.key,
    required this.appBar,
    required this.body,
    required this.selectedIndex,
    required this.onSelected,
    this.badges = const {},
  });

  /// Counts shown on destinations, e.g. pending invitations.
  final Map<int, int> badges;
  Widget _icon(int index) {
    final count = badges[index] ?? 0;
    final icon = Icon(_destinations[index].$1);
    return count > 0
        ? Badge(
            key: ValueKey('workspace-badge-$index'),
            label: Text('$count'),
            child: icon,
          )
        : icon;
  }

  final PreferredSizeWidget appBar;
  final Widget body;
  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final wide = wideMobileWindow(box.biggest);
      return Scaffold(
        appBar: appBar,
        body: Row(
          children: [
            if (wide) ...[
              SafeArea(
                right: false,
                child: NavigationRail(
                  key: const ValueKey('workspace-rail'),
                  selectedIndex: selectedIndex,
                  onDestinationSelected: onSelected,
                  labelType: NavigationRailLabelType.all,
                  scrollable: true,
                  destinations: [
                    for (final (index, item) in _destinations.indexed)
                      NavigationRailDestination(
                        icon: _icon(index),
                        label: Text(
                          item.$2,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
              const VerticalDivider(width: 1),
            ],
            Expanded(
              key: const ValueKey('workspace-content'),
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxWidth: selectedIndex == 0 ? 1080 : 720,
                  ),
                  child: body,
                ),
              ),
            ),
          ],
        ),
        bottomNavigationBar: wide
            ? null
            : SafeArea(
                minimum: const EdgeInsets.fromLTRB(14, 0, 14, 10),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(30),
                  child: BackdropFilter(
                    filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: sanserGlassStrong,
                        borderRadius: BorderRadius.circular(30),
                        border: Border.all(color: sanserGlassBorder),
                      ),
                      // The pill already sits inside the safe area; without
                      // this the bar adds the notch and home-indicator
                      // insets again as empty space inside the pill.
                      child: MediaQuery(
                        data: MediaQuery.of(context)
                            .removePadding(removeTop: true, removeBottom: true)
                            .removeViewPadding(
                              removeTop: true,
                              removeBottom: true,
                            )
                            .removeViewInsets(removeBottom: true),
                        child: NavigationBar(
                          selectedIndex: selectedIndex,
                          onDestinationSelected: onSelected,
                          destinations: [
                            for (final (index, item) in _destinations.indexed)
                              NavigationDestination(
                                icon: _icon(index),
                                label: item.$2,
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
      );
    },
  );
}

/// Natural card height, with no fixed aspect ratio that could clip large text.
class MobileDeviceCards extends StatelessWidget {
  const MobileDeviceCards({super.key, required this.children});
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final scale = (MediaQuery.textScalerOf(context).scale(16) / 16).clamp(
        1.0,
        2.0,
      );
      final columns = box.maxWidth >= 2 * 320 * scale + 14 ? 2 : 1;
      final width = (box.maxWidth - (columns - 1) * 14) / columns;
      return Wrap(
        spacing: 14,
        runSpacing: 14,
        children: [
          for (final card in children) SizedBox(width: width, child: card),
        ],
      );
    },
  );
}
