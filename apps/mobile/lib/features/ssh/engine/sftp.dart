import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:dartssh2/dartssh2.dart';

/// One entry in a remote directory.
class RemoteEntry {
  const RemoteEntry({required this.name, required this.isDir, required this.isLink, this.size, this.modified});
  final String name;
  final bool isDir;
  final bool isLink;
  final int? size;
  final DateTime? modified;
}

class SftpFailure implements Exception {
  const SftpFailure(this.message, {this.permission = false, this.missing = false, this.exists = false});
  final String message;
  final bool permission, missing, exists;
  @override
  String toString() => message;
}

class _KeepTemp implements Exception {
  const _KeepTemp(this.failure);
  final SftpFailure failure;
}

/// Thrown when a transfer was cancelled by the user.
class TransferCancelled implements Exception {
  const TransferCancelled();
}

/// Cooperative cancel flag for one transfer.
class CancelToken {
  bool _cancelled = false;
  final _listeners = <void Function()>[];
  bool get cancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final l in List.of(_listeners)) {
      l();
    }
  }

  void onCancel(void Function() f) => _listeners.add(f);
}

/// Remote paths are POSIX strings from the server; names the user types
/// become one path segment only (no "/", no "." or "..").
abstract final class RemotePath {
  static bool validName(String name) =>
      name.isNotEmpty && name != '.' && name != '..' && !name.contains('/') && !name.contains('\u0000') && name.length <= 255;

  static String join(String dir, String name) {
    if (!validName(name)) throw ArgumentError.value(name, 'name', 'not a single file name');
    return dir == '/' ? '/$name' : '$dir/$name';
  }

  static String parent(String path) {
    if (path == '/' || !path.contains('/')) return '/';
    final p = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    final i = p.lastIndexOf('/');
    return i <= 0 ? '/' : p.substring(0, i);
  }

  /// Breadcrumb segments: ('/', '/'), ('home', '/home'), ('me', '/home/me').
  static List<(String, String)> crumbs(String path) {
    final out = <(String, String)>[('/', '/')];
    var acc = '';
    for (final s in path.split('/').where((s) => s.isNotEmpty)) {
      acc = '$acc/$s';
      out.add((s, acc));
    }
    return out;
  }
}

/// SFTP on an open SSH connection. Uploads land under a temporary name and
/// are renamed only when complete; downloads are written to a local `.part`
/// file. A cancelled or failed transfer leaves neither behind.
abstract interface class RemoteFs {
  Future<String> home();
  Future<List<RemoteEntry>> list(String dir);
  Future<RemoteEntry?> stat(String path);
  Future<void> mkdir(String path);
  Future<void> rename(String from, String to);
  Future<void> removeFile(String path);
  /// Removes an empty directory only.
  Future<void> removeDir(String path);
  /// [onTemp] gets the temporary remote path once the server has created it
  /// for us (exclusively: it did not exist), and is awaited before any data
  /// is written, so the caller can record it as its own. [onTempGone] is
  /// called only once that file is confirmed gone (renamed to the real name,
  /// or removed). If neither happens, the file may still be on the host.
  Future<void> upload(File local, String remoteDir, String name, {required bool overwrite, void Function(int done)? onProgress, CancelToken? cancel, Future<void> Function(String tmpPath)? onTemp, void Function(String tmpPath)? onTempGone});
  Future<void> download(String remotePath, File local, {void Function(int done)? onProgress, CancelToken? cancel});
  Future<void> close();
}

class DartsshFs implements RemoteFs {
  DartsshFs(this._c);
  final SftpClient _c;

  static SftpFailure _map(Object e, String what) {
    if (e is SftpStatusError) {
      return switch (e.code) {
        SftpStatusCode.permissionDenied => SftpFailure('Permission denied: $what', permission: true),
        SftpStatusCode.noSuchFile => SftpFailure('Not found: $what', missing: true),
        _ => SftpFailure('${e.message.isEmpty ? 'Failed' : e.message}: $what'),
      };
    }
    if (e is SftpFailure) return e;
    return SftpFailure('Failed: $what');
  }

  @override
  Future<String> home() async {
    try {
      return await _c.absolute('.');
    } catch (e) {
      throw _map(e, 'home directory');
    }
  }

  @override
  Future<List<RemoteEntry>> list(String dir) async {
    try {
      final names = await _c.listdir(dir);
      final out = <RemoteEntry>[
        for (final n in names)
          if (n.filename != '.' && n.filename != '..')
            RemoteEntry(
              name: n.filename,
              isDir: n.attr.isDirectory,
              isLink: n.attr.isSymbolicLink,
              size: n.attr.size,
              modified: n.attr.modifyTime == null ? null : DateTime.fromMillisecondsSinceEpoch(n.attr.modifyTime! * 1000),
            ),
      ];
      out.sort((a, b) => a.isDir != b.isDir ? (a.isDir ? -1 : 1) : a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      return out;
    } catch (e) {
      throw _map(e, dir);
    }
  }

  @override
  Future<RemoteEntry?> stat(String path) async {
    try {
      final a = await _c.stat(path);
      return RemoteEntry(name: path.split('/').last, isDir: a.isDirectory, isLink: false, size: a.size);
    } on SftpStatusError catch (e) {
      if (e.code == SftpStatusCode.noSuchFile) return null;
      throw _map(e, path);
    }
  }

  @override
  Future<void> mkdir(String path) => _guard(() => _c.mkdir(path), path);
  @override
  Future<void> rename(String from, String to) async {
    if (await stat(to) != null) throw SftpFailure('Already exists: $to', exists: true);
    await _guard(() => _c.rename(from, to), from);
  }

  @override
  Future<void> removeFile(String path) => _guard(() => _c.remove(path), path);
  @override
  Future<void> removeDir(String path) => _guard(() => _c.rmdir(path), path);

  Future<void> _guard(Future<void> Function() f, String what) async {
    try {
      await f();
    } catch (e) {
      throw _map(e, what);
    }
  }

  /// Unfinished uploads in [dir] that this phone itself started ([owned]:
  /// full temp paths from its PartialLedger) and that no upload on this
  /// screen is still writing ([running]). Names alone never qualify.
  static List<RemoteEntry> leftoverPartials(List<RemoteEntry> entries, String dir, {required Set<String> owned, Set<String> running = const {}}) => [
        for (final e in entries)
          if (!e.isDir && !e.isLink && owned.contains(RemotePath.join(dir, e.name)) && !running.contains(RemotePath.join(dir, e.name))) e,
      ];

  /// Tests: take the plain SFTP v3 path even on OpenSSH.
  static bool plainRenameForTest = false;

  /// Whether the server replaces the target on rename (OpenSSH
  /// posix-rename). dartssh2 uses the extension whenever it is offered.
  Future<bool> get _atomicRename async {
    if (plainRenameForTest) return false;
    try {
      return (await _c.handshake).extensions['posix-rename@openssh.com'] == '1';
    } catch (_) {
      return false;
    }
  }

  /// Plain SFTP v3 rename does not replace. Move the old file aside first,
  /// so that at every step either the old or the new file is at [target].
  /// On failure the old file goes back. If even that fails, both files stay
  /// on the host and the error names them: nothing is deleted.
  Future<void> _swapIn(String tmp, String target, String name) async {
    final dir = RemotePath.parent(target);
    final old = RemotePath.join(dir, _tmpName(name).replaceFirst('.pygg-part-', '.pygg-old-'));
    String base(String p) => p.substring(p.lastIndexOf('/') + 1);
    final halfWay = _KeepTemp(SftpFailure('Upload stopped half-way. If $name is missing, the old file is at ${base(old)} and the new one at ${base(tmp)}.'));
    try {
      await _c.rename(target, old);
    } catch (_) {
      // The reply may be lost after the server moved it. Only when the old
      // file is surely still in place is this a plain failure.
      var inPlace = false;
      try {
        // Something at the target and nothing moved aside: the move did
        // not happen.
        inPlace = await stat(target) != null && await stat(old) == null;
      } catch (_) {}
      if (inPlace) rethrow;
      throw halfWay;
    }
    try {
      await _c.rename(tmp, target);
    } catch (_) {
      try {
        await _c.rename(old, target);
      } catch (_) {
        throw halfWay;
      }
      rethrow;
    }
    // The old version was replaced on purpose. Try twice; if it still
    // cannot be removed it stays as a hidden .pygg-old- file.
    for (var i = 0; i < 2; i++) {
      try {
        await _c.remove(old);
        return;
      } catch (_) {}
    }
  }

  static String _tmpName(String name) {
    final r = Random.secure();
    final tag = List.generate(6, (_) => r.nextInt(36).toRadixString(36)).join();
    final base = name.length > 200 ? name.substring(0, 200) : name;
    return '.$base.pygg-part-$tag';
  }

  @override
  Future<void> upload(File local, String remoteDir, String name, {required bool overwrite, void Function(int done)? onProgress, CancelToken? cancel, Future<void> Function(String tmpPath)? onTemp, void Function(String tmpPath)? onTempGone}) async {
    final target = RemotePath.join(remoteDir, name);
    final existing = await stat(target);
    if (existing != null && (existing.isDir || !overwrite)) throw SftpFailure('Already exists: $name', exists: true);
    final tmp = RemotePath.join(remoteDir, _tmpName(name));
    SftpFile? f;
    var wrote = false;
    try {
      f = await _c.open(tmp, mode: SftpFileOpenMode.create | SftpFileOpenMode.write | SftpFileOpenMode.exclusive);
      wrote = true;
      // Ours for sure now (exclusive create): record it before writing.
      await onTemp?.call(tmp);
      final writer = f.write(local.openRead().map((c) => c is Uint8List ? c : Uint8List.fromList(c)), onProgress: onProgress);
      cancel?.onCancel(() => writer.abort());
      await writer.done;
      if (cancel?.cancelled ?? false) throw const TransferCancelled();
      await f.close();
      f = null;
      // A file may have appeared at the target during the upload. Without
      // permission to overwrite, look again right before the rename
      // (posix-rename would replace it silently).
      if (existing == null && await stat(target) != null) throw SftpFailure('Already exists: $name', exists: true);
      if (existing == null || await _atomicRename) {
        // posix-rename@openssh.com replaces the target in one step.
        await _c.rename(tmp, target);
      } else {
        await _swapIn(tmp, target, name);
      }
      wrote = false;
      onTempGone?.call(tmp);
    } catch (e) {
      if (e is _KeepTemp) {
        // The new file may be the only copy left: it is no longer a
        // partial that cleanup may remove.
        wrote = false;
        onTempGone?.call(tmp);
        throw e.failure;
      }
      if (e is TransferCancelled) rethrow;
      if (cancel?.cancelled ?? false) throw const TransferCancelled();
      throw _map(e, name);
    } finally {
      try {
        await f?.close();
      } catch (_) {}
      if (wrote) {
        try {
          await _c.remove(tmp);
          onTempGone?.call(tmp);
        } catch (_) {}
      }
    }
  }

  @override
  Future<void> download(String remotePath, File local, {void Function(int done)? onProgress, CancelToken? cancel}) async {
    final part = File('${local.path}.part');
    IOSink? sink;
    SftpFile? f;
    StreamSubscription<Uint8List>? sub;
    try {
      f = await _c.open(remotePath);
      sink = part.openWrite();
      final done = Completer<void>();
      var n = 0;
      sub = f.read().listen(
        (chunk) {
          sink!.add(chunk);
          n += chunk.length;
          onProgress?.call(n);
        },
        onError: (Object e, StackTrace s) {
          if (!done.isCompleted) done.completeError(e, s);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      cancel?.onCancel(() {
        sub?.cancel();
        if (!done.isCompleted) done.completeError(const TransferCancelled());
      });
      await done.future;
      await sink.flush();
      await sink.close();
      sink = null;
      await part.rename(local.path);
    } catch (e) {
      await sub?.cancel();
      try {
        await sink?.close();
      } catch (_) {}
      if (await part.exists()) await part.delete();
      if (e is TransferCancelled || (cancel?.cancelled ?? false)) throw const TransferCancelled();
      throw _map(e, remotePath);
    } finally {
      try {
        await f?.close();
      } catch (_) {}
    }
  }

  @override
  Future<void> close() async => _c.close();
}
