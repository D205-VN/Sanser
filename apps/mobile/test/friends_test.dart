import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sanser_mobile/src/api.dart';
import 'package:sanser_mobile/src/controller.dart';
import 'package:sanser_mobile/src/friends_screen.dart';
import 'controller_test.dart' show TestEngine;
import 'widget_test.dart' show MemorySecrets;

class FriendsController extends MobileController {
  FriendsController() : super(SanserApi(MemorySecrets()), TestEngine());
  final actions = <String>[];
  @override
  Future<bool> acceptFriend(String id) async {
    actions.add('accept $id');
    return true;
  }

  @override
  Future<bool> setFriendAccess(
    String id,
    String hostDeviceId,
    String level,
  ) async {
    actions.add('access $id $hostDeviceId $level');
    return true;
  }

  @override
  Future<void> connectFriend(Json computer) async {
    actions.add('connect ${computer['id']}');
  }
}

void main() {
  testWidgets('friends tab shows the code, answers requests and shares', (
    tester,
  ) async {
    final c = FriendsController()
      ..friends = {
        'code': 'K7QM-4XHP',
        'friends': [
          {
            'id': 'f2',
            'name': 'Alice',
            'state': 'accepted',
            'shared': [
              {'hostDeviceId': 'h1', 'allowControl': false},
            ],
          },
          {'id': 'f1', 'name': 'Carol', 'state': 'incoming', 'shared': []},
        ],
      }
      ..friendComputers = {
        'f2': [
          {
            'id': 'a1',
            'name': 'Alice PC',
            'online': true,
            'allowControl': true,
          },
          {
            'id': 'a2',
            'name': 'Alice Mac',
            'online': false,
            'allowControl': false,
          },
        ],
      }
      ..devices = [
        {'id': 'h1', 'name': 'Bob Desktop', 'deviceRole': 'host'},
      ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: FriendsPanel(controller: c)),
        ),
      ),
    );
    expect(find.text('K7QM-4XHP'), findsOneWidget);
    // The request waiting for an answer is listed first.
    expect(
      tester.getTopLeft(find.text('Carol')).dy,
      lessThan(tester.getTopLeft(find.text('Alice')).dy),
    );
    expect(find.text('Alice PC'), findsOneWidget);

    // Look-alike characters are refused before anything is sent.
    await tester.enterText(
      find.byKey(const Key('friend-code-input')),
      'ABCD-0123',
    );
    await tester.pump();
    final send = find.widgetWithText(FilledButton, 'Gửi lời mời');
    expect(tester.widget<FilledButton>(send).onPressed, isNull);
    await tester.enterText(
      find.byKey(const Key('friend-code-input')),
      'abcd 2345',
    );
    await tester.pump();
    expect(tester.widget<FilledButton>(send).onPressed, isNotNull);

    await tester.tap(find.text('Chấp nhận'));
    final connect = find.widgetWithText(FilledButton, 'Kết nối');
    expect(connect, findsNWidgets(2));
    // An offline computer cannot be asked.
    expect(tester.widget<FilledButton>(connect.last).onPressed, isNull);
    await tester.ensureVisible(connect.first);
    await tester.tap(connect.first);
    expect(c.actions, ['accept f1', 'connect a1']);
    expect(
      MobileController.shareLevel(c.friends!['friends'][0] as Json, 'h1'),
      'view',
    );
  });
}
