import 'dart:io';

import 'package:image_picker/image_picker.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

/// Owns the `attachments/` folder inside the app documents directory.
/// The database only stores file names relative to that folder.
class AttachmentService {
  AttachmentService({Directory? directory}) : _dir = directory;
  Directory? _dir;

  Future<Directory> attachmentsDir() async {
    if (_dir != null) return _dir!;
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'attachments'));
    await dir.create(recursive: true);
    return _dir = dir;
  }

  Future<File> fileFor(String fileName) async =>
      File(p.join((await attachmentsDir()).path, p.basename(fileName)));

  Future<String> storeFile(String path) async {
    final name = '${const Uuid().v4()}${p.extension(path)}';
    await File(path).copy((await fileFor(name)).path);
    return name;
  }

  Future<void> sweep(Set<String> referenced) async {
    final dir = await attachmentsDir();
    await for (final file in dir.list()) {
      if (file is File && !referenced.contains(p.basename(file.path))) {
        try {
          await file.delete();
        } on FileSystemException {
          // Housekeeping only. The next start tries again.
        }
      }
    }
  }

  /// Opens the system picker / camera and copies the image into the
  /// attachments folder. Returns the stored file name, or null if cancelled.
  Future<String?> pickImage({required bool fromCamera}) async {
    final picked = await ImagePicker().pickImage(
      source: fromCamera ? ImageSource.camera : ImageSource.gallery,
      maxWidth: 2400,
      maxHeight: 2400,
      imageQuality: 88,
    );
    if (picked == null) return null;
    final ext = p.extension(picked.path).isEmpty
        ? '.jpg'
        : p.extension(picked.path);
    final name = '${const Uuid().v4()}$ext';
    final target = await fileFor(name);
    await File(picked.path).copy(target.path);
    return name;
  }

  /// Moves a finished recording out of the cache, leaving no second copy.
  Future<String> storeRecording(String path) async {
    final name = await storeFile(path);
    try {
      await File(path).delete();
    } on FileSystemException {
      // Startup clears old recordings from the cache.
    }
    return name;
  }

  Future<void> deleteFile(String fileName) async {
    final f = await fileFor(fileName);
    if (await f.exists()) await f.delete();
  }
}
