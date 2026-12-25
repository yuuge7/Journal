import 'package:flutter/material.dart';

/// A message with an Undo that goes away by itself.
///
/// Flutter keeps a snack bar with an action on screen until it is dismissed,
/// unless told otherwise. Here it would sit on top of the Write button.
SnackBar undoSnackBar(String message, VoidCallback onUndo) => SnackBar(
  content: Text(message),
  duration: const Duration(seconds: 6),
  persist: false,
  action: SnackBarAction(label: 'Undo', onPressed: onUndo),
);
