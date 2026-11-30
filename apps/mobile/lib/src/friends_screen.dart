import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'api.dart';
import 'controller.dart';
import 'design_tokens.dart';

/// Friends: connect to computers of another account and share yours.
class FriendsPanel extends StatefulWidget {
  final MobileController controller;
  const FriendsPanel({super.key, required this.controller});
  @override
  State<FriendsPanel> createState() => _FriendsPanelState();
}

class _FriendsPanelState extends State<FriendsPanel> {
  final _code = TextEditingController();
  MobileController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.loadFriends();
  }

  @override
  void dispose() {
    _code.dispose();
    super.dispose();
  }

  static bool validCode(String value) => RegExp(
    r'^[2-9A-HJ-NP-Z]{8}$',
  ).hasMatch(value.replaceAll(RegExp(r'[\s-]'), '').toUpperCase());

  Future<void> _add() async {
    if (!validCode(_code.text)) return;
    if (await c.addFriend(_code.text)) _code.clear();
  }

  Future<void> _remove(Json friend) async {
    if (friend['state'] == 'accepted') {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Huỷ kết bạn với ${friend['name']}?'),
          content: const Text(
            'Các máy hai bên đã chia sẻ cho nhau sẽ ngừng chia sẻ, và mọi kết nối giữa hai người sẽ ngắt ngay.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Không'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Huỷ kết bạn'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    await c.removeFriend(friend['id'] as String);
  }

  @override
  Widget build(BuildContext context) {
    final overview = c.friends;
    final code = overview?['code'] as String? ?? '';
    final order = {'incoming': 0, 'accepted': 1, 'outgoing': 2};
    final friends =
        (overview?['friends'] as List? ?? []).whereType<Json>().toList()..sort(
          (a, b) =>
              (order[a['state']] ?? 3).compareTo(order[b['state']] ?? 3) != 0
              ? (order[a['state']] ?? 3).compareTo(order[b['state']] ?? 3)
              : (a['name'] as String? ?? '').compareTo(
                  b['name'] as String? ?? '',
                ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Mã bạn bè của bạn',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Đưa mã này cho bạn bè để họ thêm bạn. Mã không tiết lộ gì khác về tài khoản của bạn.',
                  style: TextStyle(color: SanserTokens.muted),
                ),
                const SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(
                      child: SelectableText(
                        code.isEmpty ? '····-····' : code,
                        key: const Key('friend-code'),
                        style: const TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 3,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Sao chép mã',
                      onPressed: code.isEmpty
                          ? null
                          : () => Clipboard.setData(ClipboardData(text: code)),
                      icon: const Icon(Icons.copy_rounded),
                    ),
                    IconButton(
                      tooltip: 'Đổi mã',
                      onPressed: c.busy || code.isEmpty
                          ? null
                          : () => c.newFriendCode(),
                      icon: const Icon(Icons.autorenew_rounded),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  'Thêm bạn',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16),
                ),
                const SizedBox(height: 12),
                TextField(
                  key: const Key('friend-code-input'),
                  controller: _code,
                  textCapitalization: TextCapitalization.characters,
                  autocorrect: false,
                  maxLength: 12,
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _add(),
                  decoration: const InputDecoration(
                    labelText: 'Mã bạn bè',
                    hintText: 'ABCD-2345',
                    counterText: '',
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton(
                  onPressed: c.busy || !validCode(_code.text) ? null : _add,
                  child: const Text('Gửi lời mời'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 14),
        if (overview != null && friends.isEmpty)
          const Card(
            child: Padding(
              padding: EdgeInsets.all(22),
              child: Text(
                'Chưa có bạn bè. Khi họ chấp nhận, mỗi người tự chọn máy nào người kia được dùng.',
                style: TextStyle(color: SanserTokens.muted),
              ),
            ),
          ),
        for (final friend in friends) ...[
          _FriendCard(
            friend: friend,
            controller: c,
            onRemove: () => _remove(friend),
          ),
          const SizedBox(height: 14),
        ],
      ],
    );
  }
}

class _FriendCard extends StatelessWidget {
  final Json friend;
  final MobileController controller;
  final VoidCallback onRemove;
  const _FriendCard({
    required this.friend,
    required this.controller,
    required this.onRemove,
  });

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final id = friend['id'] as String;
    final name = friend['name'] as String? ?? '';
    final state = friend['state'];
    final theirs = c.friendComputers[id] ?? const <Json>[];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                CircleAvatar(
                  child: Text(name.isEmpty ? '?' : name[0].toUpperCase()),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        name,
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        state == 'accepted'
                            ? 'Bạn bè'
                            : state == 'incoming'
                            ? 'Muốn kết bạn với bạn'
                            : 'Đang chờ người đó chấp nhận',
                        style: const TextStyle(color: SanserTokens.muted),
                      ),
                    ],
                  ),
                ),
                if (state == 'accepted')
                  IconButton(
                    tooltip: 'Huỷ kết bạn',
                    onPressed: c.busy ? null : onRemove,
                    icon: const Icon(Icons.person_remove_outlined),
                  ),
              ],
            ),
            if (state == 'incoming') ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: c.busy ? null : onRemove,
                      child: const Text('Từ chối'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: c.busy ? null : () => c.acceptFriend(id),
                      child: const Text('Chấp nhận'),
                    ),
                  ),
                ],
              ),
            ],
            if (state == 'outgoing') ...[
              const SizedBox(height: 10),
              OutlinedButton(
                onPressed: c.busy ? null : onRemove,
                child: const Text('Huỷ lời mời'),
              ),
            ],
            if (state == 'accepted') ...[
              const SizedBox(height: 16),
              const Text(
                'Máy của họ',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              if (theirs.isEmpty)
                Text(
                  '$name chưa chia sẻ máy nào cho bạn.',
                  style: const TextStyle(color: SanserTokens.muted),
                ),
              for (final computer in theirs)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    Icons.computer_rounded,
                    color: computer['online'] == true
                        ? const Color(0xff78dfc0)
                        : SanserTokens.muted,
                  ),
                  title: Text(computer['name'] as String? ?? ''),
                  subtitle: Text(
                    '${computer['online'] == true ? 'Trực tuyến' : 'Ngoại tuyến'} · ${computer['allowControl'] == true ? 'Xem và điều khiển' : 'Chỉ xem'}',
                  ),
                  trailing: FilledButton(
                    onPressed:
                        c.busy || c.active != null || computer['online'] != true
                        ? null
                        : () => c.connectFriend(computer),
                    child: const Text('Kết nối'),
                  ),
                ),
              const SizedBox(height: 12),
              const Text(
                'Máy của bạn mà họ được dùng',
                style: TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 6),
              if (c.devices.isEmpty)
                const Text(
                  'Bật Host trên một máy tính để có thể chia sẻ máy đó.',
                  style: TextStyle(color: SanserTokens.muted),
                ),
              for (final device in c.devices)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Expanded(child: Text(device['name'] as String? ?? '')),
                      DropdownButton<String>(
                        value: MobileController.shareLevel(
                          friend,
                          device['id'] as String,
                        ),
                        onChanged: c.busy
                            ? null
                            : (level) {
                                if (level == null) return;
                                c.setFriendAccess(
                                  id,
                                  device['id'] as String,
                                  level,
                                );
                              },
                        items: const [
                          DropdownMenuItem(
                            value: 'none',
                            child: Text('Không chia sẻ'),
                          ),
                          DropdownMenuItem(
                            value: 'view',
                            child: Text('Chỉ xem'),
                          ),
                          DropdownMenuItem(
                            value: 'control',
                            child: Text('Xem và điều khiển'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              if (c.devices.isNotEmpty)
                const Text(
                  'Bạn vẫn phải chấp nhận từng yêu cầu trên máy đó. Giảm quyền sẽ ngắt kết nối hiện tại của họ.',
                  style: TextStyle(color: SanserTokens.muted, fontSize: 13),
                ),
            ],
          ],
        ),
      ),
    );
  }
}
