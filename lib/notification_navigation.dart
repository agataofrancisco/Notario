import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'features/auth/presentation/bloc/auth_bloc.dart';
import 'features/auth/presentation/bloc/auth_state.dart';
import 'features/notes/data/repositories/note_repository.dart';
import 'features/notes/presentation/screens/note_form_screen.dart';
import 'features/notes/presentation/screens/note_list_screen.dart';
import 'features/tasks/data/repositories/task_repository.dart';
import 'features/tasks/presentation/bloc/execution_bloc.dart';
import 'features/tasks/presentation/screens/execution_screen.dart';
import 'features/tasks/presentation/screens/task_list_screen.dart';

const _focusKinds = {'task_start', 'timer_end', 'timer_warn', 'execution'};

/// Opens the screen a tapped notification refers to. Records that no longer
/// exist, belong to someone else or are finished lead to the matching list.
Future<void> openNotificationPayload(
    NavigatorState navigator, String payload) async {
  final separator = payload.indexOf(':');
  if (separator < 0) return;
  final kind = payload.substring(0, separator);
  final id = payload.substring(separator + 1);

  final context = navigator.context;
  final auth = context.read<AuthBloc>().state;
  if (auth is! AuthAuthenticated) return;
  final userId = auth.user.uid;

  Widget? screen;
  if (kind == 'task') {
    screen = const TaskListScreen();
  } else if (_focusKinds.contains(kind)) {
    // The focus screen for this task is already open; the tap only needed to
    // bring the app forward.
    if (ExecutionBloc.isFocusOpen(id)) return;
    final task = await _orNull(context.read<TaskRepository>().getById(id));
    final canFocus = task != null &&
        task.userId == userId &&
        (task.isPendente || task.isEmExecucao);
    screen = canFocus ? ExecutionScreen(task: task) : const TaskListScreen();
  } else if (kind == 'note') {
    final note = await _orNull(context.read<NoteRepository>().getById(id));
    screen = note != null && note.userId == userId
        ? NoteFormScreen(note: note)
        : const NoteListScreen();
  }
  if (screen == null || !navigator.mounted) return;
  final destination = screen;
  await navigator.push(MaterialPageRoute<void>(builder: (_) => destination));
}

/// A record that cannot be read is treated as missing, so the tap still opens
/// the matching list, which shows and retries the storage problem.
Future<T?> _orNull<T>(Future<T?> lookup) async {
  try {
    return await lookup;
  } catch (_) {
    return null;
  }
}
