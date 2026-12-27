import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:notario/core/config/app_timezone.dart';
import 'package:notario/core/services/notification_service.dart';
import 'package:notario/features/notes/data/repositories/note_repository.dart';
import 'package:notario/features/notes/domain/entities/note.dart';
import 'package:notario/features/notes/presentation/bloc/note_bloc.dart';
import 'package:notario/features/notes/presentation/widgets/note_card.dart';

import 'support/fake_notification_channel.dart';

class _MemoryNoteRepository extends NoteRepository {
  final saved = <Note>[];

  @override
  Future<void> create(Note note) async => saved.add(note);

  @override
  Future<void> update(Note note) async {
    saved
      ..removeWhere((existing) => existing.id == note.id)
      ..add(note);
  }

  @override
  Future<void> delete(String id) async =>
      saved.removeWhere((note) => note.id == id);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeNotificationChannel channel;
  late _MemoryNoteRepository repository;
  late NoteBloc bloc;

  Note note({DateTime? reminder}) {
    final created = DateTime.utc(2026, 12, 1, 8);
    return Note(
      id: 'n1',
      userId: 'user-1',
      titulo: 'Ligar ao cliente',
      conteudo: 'Confirmar a escritura',
      lembrete: reminder,
      criadoEm: created,
      atualizadoEm: created,
    );
  }

  setUp(() {
    AppTimeZone.initialize();
    channel = FakeNotificationChannel()..install();
    repository = _MemoryNoteRepository();
    bloc = NoteBloc(
      repository: repository,
      notificationService: NotificationService(),
    );
  });

  tearDown(() async {
    await bloc.close();
    channel.uninstall();
  });

  Future<NoteState> dispatch(NoteEvent event) {
    final next = bloc.stream.first;
    bloc.add(event);
    return next.timeout(const Duration(seconds: 5));
  }

  final tomorrow = DateTime.now().toUtc().add(const Duration(days: 1));

  test('a future reminder is scheduled in Luanda time', () async {
    await dispatch(NoteCreateRequested(note(reminder: tomorrow)));
    expect(channel.payloads, ['note:n1']);
    expect(channel.timeOf('note:n1'), sameInstantAs(tomorrow));
  });

  test('moving a reminder replaces the previous one', () async {
    await dispatch(NoteCreateRequested(note(reminder: tomorrow)));
    final later = tomorrow.add(const Duration(hours: 3));
    await dispatch(NoteUpdateRequested(note(reminder: later)));
    expect(channel.payloads, ['note:n1']);
    expect(channel.timeOf('note:n1'), sameInstantAs(later));
  });

  test('removing the reminder cancels the notification', () async {
    await dispatch(NoteCreateRequested(note(reminder: tomorrow)));
    await dispatch(NoteUpdateRequested(note()));
    expect(channel.payloads, isEmpty);
  });

  test('deleting the note cancels the notification', () async {
    await dispatch(NoteCreateRequested(note(reminder: tomorrow)));
    await dispatch(const NoteDeleteRequested('n1'));
    expect(channel.payloads, isEmpty);
    expect(repository.saved, isEmpty);
  });

  test('a note is saved with a delayed reminder without exact alarms',
      () async {
    channel.exactAlarmsAllowed = false;
    final state = await dispatch(NoteCreateRequested(note(reminder: tomorrow)));
    expect(state, isA<NoteOperationSuccess>());
    expect((state as NoteOperationSuccess).message, contains('atrasados'));
    expect(repository.saved, hasLength(1));
    expect(channel.payloads, ['note:n1']);
  });

  test('a notification failure still reports the note as saved', () async {
    channel.failing = true;
    final state = await dispatch(NoteCreateRequested(note(reminder: tomorrow)));
    expect(state, isA<NoteOperationSuccess>());
    expect((state as NoteOperationSuccess).message,
        contains('Não foi possível agendar o aviso.'));
    expect(repository.saved, hasLength(1));
    expect(await dispatch(const NoteDeleteRequested('n1')),
        isA<NoteOperationSuccess>());
  });

  test('dates are stored in UTC and old values are read as Luanda time', () {
    final stored =
        note(reminder: AppTimeZone.at(DateTime(2026, 12, 30), 15, 0)).toMap();
    expect(stored['data_lembrete'], '2026-12-30T14:00:00.000Z');

    final legacy = Note.fromMap(
        {...stored, 'data_lembrete': '2026-12-30T08:30:00.000'});
    expect(legacy.lembrete!.isAtSameMomentAs(DateTime.utc(2026, 12, 30, 7, 30)),
        isTrue);
    expect(legacy.toMap()['data_lembrete'], '2026-12-30T07:30:00.000Z');
  });

  testWidgets('the card shows the reminder in Luanda time', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: NoteCard(note: note(reminder: DateTime.utc(2099, 12, 30, 14))),
    ));
    expect(find.text('Lembrete: 30/12/2099 15:00'), findsOneWidget);
  });
}
