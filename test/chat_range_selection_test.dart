import 'package:conest/src/models.dart';
import 'package:conest/src/ui/chat_range_selection.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('reversing a drag keeps earlier picks and skips empty gutters', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final messages = List.generate(
      4,
      (i) => ChatMessage(
        id: 'm$i',
        conversationId: 'conversation',
        senderDeviceId: i == 0 ? 'peer' : 'self',
        recipientDeviceId: i == 0 ? 'self' : 'peer',
        body: 'line $i',
        outbound: i != 0,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2026, 1, 1, 0, i),
      ),
    );
    final selected = MessageSelection()..add(messages[1]);
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 300,
            height: 360,
            child: StatefulBuilder(
              builder: (context, update) => ChatRangeSelection(
                messages: messages,
                scroll: scroll,
                selected: selected,
                onEdit: update,
                child: ListView(
                  padding: const EdgeInsets.all(18),
                  reverse: true,
                  controller: scroll,
                  children: [
                    for (var i = 3; i >= 0; i--)
                      MessageRangeTarget(
                        index: i,
                        child: SizedBox(
                          height: 40,
                          child: Text(messages[i].body),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final list = tester.getRect(find.byType(ChatRangeSelection));
    final origin = tester.getCenter(find.text('line 2'));
    final press = await tester.startGesture(origin);
    await tester.pump(const Duration(milliseconds: 600));
    expect(selected.ids, {'m1', 'm2'});
    await press.moveTo(list.topCenter - const Offset(0, 5));
    await tester.pump();
    expect(selected.ids, {'m0', 'm1', 'm2'});
    expect(selected.allOutbound, isFalse);
    await press.moveTo(list.bottomCenter + const Offset(0, 5));
    await tester.pump();
    expect(selected.ids, {'m1', 'm2', 'm3'});
    expect(selected.allOutbound, isTrue);
    await press.moveTo(origin);
    await press.up();
    await tester.pump();
    expect(selected.ids, {'m1', 'm2'});
  });

  testWidgets('a held edge scrolls past recycled rows and stops on release', (
    tester,
  ) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final selection = MessageSelection();
    final selected = selection.ids;
    final messages = List.generate(
      200,
      (i) => ChatMessage(
        id: 'm$i',
        conversationId: 'conversation',
        senderDeviceId: 'peer',
        recipientDeviceId: 'self',
        body: 'line $i',
        outbound: false,
        state: DeliveryState.delivered,
        createdAt: DateTime.utc(2026, 1, 1, 0, i),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: 300,
            height: 320,
            child: StatefulBuilder(
              builder: (context, update) => ChatRangeSelection(
                messages: messages,
                scroll: scroll,
                selected: selection,
                onEdit: update,
                child: ListView.builder(
                  reverse: true,
                  itemCount: messages.length,
                  controller: scroll,
                  itemExtent: 40,
                  itemBuilder: (context, i) {
                    final index = messages.length - 1 - i;
                    return MessageRangeTarget(
                      index: index,
                      child: Text(messages[index].body),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final list = tester.getRect(find.byType(ChatRangeSelection));
    final gesture = await tester.startGesture(
      tester.getCenter(find.text('line 196')),
    );
    await tester.pump(const Duration(milliseconds: 600));
    expect(selected, {'m196'});
    await gesture.moveTo(list.topCenter + const Offset(0, 3));
    for (var i = 0; i < 50; i++) {
      await tester.pump(const Duration(milliseconds: 32));
    }
    expect(scroll.offset, greaterThan(600));
    expect(find.text('line 196'), findsNothing);
    expect(selected.length, greaterThan(20));
    final priorCount = selected.length;
    final priorOffset = scroll.offset;
    await gesture.moveTo(list.bottomCenter - const Offset(0, 3));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 32));
    }
    expect(scroll.offset, lessThan(priorOffset));
    expect(selected.length, lessThan(priorCount));
    await gesture.up();
    final offset = scroll.offset;
    final committed = {...selected};
    await tester.pump(const Duration(milliseconds: 100));
    expect(scroll.offset, offset);
    expect(selected, committed);

    final cancel = await tester.startGesture(list.center);
    await tester.pump(const Duration(milliseconds: 600));
    await cancel.moveTo(list.topCenter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 32));
    await cancel.cancel();
    final afterCancel = scroll.offset;
    await tester.pump(const Duration(milliseconds: 100));
    expect(scroll.offset, afterCancel);
  });
}
