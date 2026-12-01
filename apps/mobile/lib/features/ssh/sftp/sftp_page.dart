import 'dart:io';
import 'package:flutter/material.dart';
import '../../../shared/components.dart';
import '../engine/sftp.dart';
import '../data/partial_ledger.dart';
import 'transfers.dart';

/// Browse and move files over SFTP on an open connection. Remote files are
/// never opened or run by the app: Download hands them to Android's "save
/// as" dialog, nothing more.
class SftpPage extends StatefulWidget {
  const SftpPage({super.key, required this.title, required this.openFs, this.local = const AndroidLocalFiles(), this.onDispose, this.ledger, this.owner});
  final String title;
  /// Records this phone's unfinished uploads on [owner] (a saved host), so
  /// only those are ever offered for cleanup. Null (quick connect): none.
  final PartialLedger? ledger;
  final String? owner;
  final Future<RemoteFs> Function() openFs;
  final LocalFiles local;
  /// Called when the page goes away (e.g. to close a connection opened
  /// only for it).
  final VoidCallback? onDispose;
  @override
  State<SftpPage> createState() => _SftpPageState();
}

class _SftpPageState extends State<SftpPage> {
  RemoteFs? fs;
  String path = '/';
  List<RemoteEntry>? entries;
  String? error;
  bool loading = true;
  bool showHidden = false;
  final transfers = Transfers();
  /// Temp paths this phone recorded as its own for this host.
  Set<String> _owned = const {};

  @override
  void initState() {
    super.initState();
    transfers.addListener(_changed);
    _open();
  }

  void _changed() => setState(() {});

  @override
  void dispose() {
    transfers.removeListener(_changed);
    transfers.dispose();
    fs?.close();
    widget.onDispose?.call();
    super.dispose();
  }

  Future<void> _open() async {
    try {
      fs = await widget.openFs();
      path = await fs!.home();
      await _list();
    } on SftpFailure catch (e) {
      setState(() => (error = e.message, loading = false));
    } on StateError {
      setState(() => (error = 'This terminal is no longer connected.', loading = false));
    }
  }

  Future<void> _list([String? to]) async {
    final f = fs;
    if (f == null) return;
    setState(() => (loading = true, error = null));
    try {
      final target = to ?? path;
      final e = await f.list(target);
      final owned = widget.ledger != null && widget.owner != null ? await widget.ledger!.owned(widget.owner!) : const <String>{};
      if (!mounted) return;
      setState(() => (path = target, entries = e, loading = false, _owned = owned));
    } on SftpFailure catch (e) {
      if (mounted) setState(() => (error = e.message, loading = false));
    }
  }

  void _snack(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s)));

  Future<String?> _askName({required String title, required String action, String initial = ''}) {
    final c = TextEditingController(text: initial);
    String? err;
    return showDialog<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, set) => AlertDialog(
          title: Text(title),
          content: TextField(
            controller: c,
            autofocus: true,
            autocorrect: false,
            decoration: InputDecoration(errorText: err),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
            FilledButton(
              onPressed: () {
                final v = c.text.trim();
                if (!RemotePath.validName(v)) {
                  set(() => err = 'One name, without "/"');
                  return;
                }
                Navigator.pop(context, v);
              },
              child: Text(action),
            ),
          ],
        ),
      ),
    ).whenComplete(c.dispose);
  }

  Future<bool> _confirm(String title, String body, String action, {bool danger = false}) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(
              style: danger ? FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error) : null,
              onPressed: () => Navigator.pop(context, true),
              child: Text(action),
            ),
          ],
        ),
      ) ==
      true;

  Future<void> _upload() async {
    final f = fs;
    if (f == null) return;
    final ({File file, String name, int size})? picked;
    try {
      picked = await widget.local.pick();
    } catch (_) {
      return _snack('The file could not be read.');
    }
    if (picked == null || !mounted) return;
    var name = picked.name;
    if (!RemotePath.validName(name)) name = name.replaceAll('/', '_');
    final dir = path;
    var overwrite = false;
    final existing = entries?.where((e) => e.name == name).firstOrNull;
    if (existing != null) {
      if (existing.isDir) {
        await widget.local.discard(picked.file);
        return _snack('A folder called "$name" is already here.');
      }
      overwrite = await _confirm('Replace "$name"?', 'A file with this name is already in $dir. The new file is uploaded under a temporary name first, so the old one is only replaced once the upload is complete.', 'Replace');
      if (!overwrite) {
        await widget.local.discard(picked.file);
        return;
      }
    }
    final t = transfers.start(name: name, upload: true, total: picked.size);
    String? tmp;
    final ledger = widget.ledger, owner = widget.owner;
    final record = ledger != null && owner != null;
    await transfers.run(
      t,
      (t) => f.upload(
        picked!.file,
        dir,
        name,
        overwrite: overwrite,
        cancel: t.cancel,
        onProgress: (n) => transfers.progress(t, n),
        onTemp: (p) async {
          tmp = p;
          if (record) {
            ledger.running.add(PartialLedger.runKey(owner, p));
            await ledger.add(owner, p);
          }
        },
        // Forgotten only once the temp file is confirmed gone; if removing
        // it failed (link down), it stays recorded for a later cleanup.
        onTempGone: (p) {
          if (record) ledger.remove(owner, p);
        },
      ),
    );
    if (tmp case final p? when record) ledger.running.remove(PartialLedger.runKey(owner, p));
    await widget.local.discard(picked.file);
    if (mounted && path == dir) await _list();
  }

  Future<void> _download(RemoteEntry e) async {
    final f = fs;
    if (f == null) return;
    final remote = RemotePath.join(path, e.name);
    final dir = await widget.local.downloadDir();
    final local = File('${dir.path}/${DateTime.now().microsecondsSinceEpoch}');
    final t = transfers.start(name: e.name, upload: false, total: e.size);
    await transfers.run(t, (t) async {
      await f.download(remote, local, cancel: t.cancel, onProgress: (n) => transfers.progress(t, n));
    });
    if (t.state != TransferState.done) return;
    try {
      final saved = await widget.local.save(local, e.name);
      if (mounted) _snack(saved ? 'Saved "${e.name}"' : 'Not saved');
    } catch (_) {
      if (mounted) _snack('"${e.name}" could not be saved on this phone.');
    } finally {
      if (await local.exists()) await local.delete();
    }
  }

  Future<void> _rename(RemoteEntry e) async {
    final dir = path; // the folder the user acted in, even if it changes meanwhile
    final n = await _askName(title: 'Rename', action: 'Rename', initial: e.name);
    if (n == null || n == e.name || fs == null) return;
    try {
      await fs!.rename(RemotePath.join(dir, e.name), RemotePath.join(dir, n));
      await _list();
    } on SftpFailure catch (x) {
      if (mounted) _snack(x.exists ? '"$n" already exists here.' : x.message);
    }
  }

  Future<void> _delete(RemoteEntry e) async {
    final what = e.isDir ? 'folder' : 'file';
    final p = RemotePath.join(path, e.name); // fixed before the dialog
    final ok = await _confirm('Delete "${e.name}"?', e.isDir ? 'Only an empty folder can be deleted from here. This cannot be undone.' : 'The file is deleted on the server. This cannot be undone.', 'Delete', danger: true);
    if (!ok || fs == null) return;
    try {
      e.isDir ? await fs!.removeDir(p) : await fs!.removeFile(p);
      await _list();
    } on SftpFailure catch (x) {
      if (mounted) _snack(e.isDir && !x.permission && !x.missing ? 'The $what is not empty, or could not be deleted.' : x.message);
    }
  }

  /// Unfinished uploads from this app (connection lost mid-transfer).
  Future<void> _removePartials(List<RemoteEntry> left) async {
    final dir = path; // [left] was listed in this folder
    final ok = await _confirm(
      left.length == 1 ? 'Remove 1 unfinished upload?' : 'Remove ${left.length} unfinished uploads?',
      'These hidden .pygg-part files were left on the host by uploads from this phone that did not finish. Your complete files are not touched.',
      'Remove',
      danger: true,
    );
    if (!ok || fs == null) return;
    var failed = 0;
    for (final e in left) {
      final p = RemotePath.join(dir, e.name);
      // Checked again right before deleting: another screen may have
      // started writing it since the list was drawn.
      if (widget.ledger!.running.contains(PartialLedger.runKey(widget.owner!, p))) continue;
      try {
        await fs!.removeFile(p);
        await widget.ledger?.remove(widget.owner!, p);
      } on SftpFailure catch (x) {
        if (x.missing) {
          await widget.ledger?.remove(widget.owner!, p);
        } else {
          failed++;
        }
      }
    }
    await _list();
    if (mounted && failed > 0) _snack('$failed could not be removed.');
  }

  Future<void> _mkdir() async {
    final n = await _askName(title: 'New folder', action: 'Create');
    if (n == null || fs == null) return;
    try {
      await fs!.mkdir(RemotePath.join(path, n));
      await _list();
    } on SftpFailure catch (x) {
      if (mounted) _snack(x.message);
    }
  }

  void _actions(RemoteEntry e) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text(e.name, style: const TextStyle(fontFamily: 'JetBrainsMono')), subtitle: Text(e.isDir ? 'Folder' : _size(e.size))),
          if (!e.isDir) ListTile(leading: const Icon(Icons.download_rounded), title: const Text('Download to this phone'), onTap: () {
            Navigator.pop(context);
            _download(e);
          }),
          ListTile(leading: const Icon(Icons.drive_file_rename_outline_rounded), title: const Text('Rename'), onTap: () {
            Navigator.pop(context);
            _rename(e);
          }),
          ListTile(leading: Icon(Icons.delete_outline_rounded, color: Theme.of(context).colorScheme.error), title: const Text('Delete'), onTap: () {
            Navigator.pop(context);
            _delete(e);
          }),
        ]),
      ),
    );
  }

  static String _size(int? b) {
    if (b == null) return '';
    if (b < 1024) return '$b B';
    if (b < 1024 * 1024) return '${(b / 1024).toStringAsFixed(1)} KB';
    if (b < 1024 * 1024 * 1024) return '${(b / 1024 / 1024).toStringAsFixed(1)} MB';
    return '${(b / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    final visible = (entries ?? const <RemoteEntry>[]).where((e) => showHidden || !e.name.startsWith('.')).toList();
    // Not while this screen is uploading: its own temp file looks the same.
    final ledger = widget.ledger, owner = widget.owner;
    final running = ledger == null || owner == null ? const <String>{} : {for (final k in ledger.running) if (k.startsWith('$owner|')) k.substring(owner.length + 1)};
    final left = !loading && error == null ? DartsshFs.leftoverPartials(entries ?? const [], path, owned: _owned, running: running) : const <RemoteEntry>[];
    return PopScope(
      canPop: !transfers.busy,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirm('Stop transfers?', 'Leaving stops the transfers in progress. Partial files are removed.', 'Stop and leave') && context.mounted) {
          transfers.cancelAll();
          Navigator.of(context).pop();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('Files'),
            Text(widget.title, style: t.bodySmall?.copyWith(color: c.onSurfaceVariant)),
          ]),
          actions: [
            IconButton(tooltip: 'New folder', onPressed: fs == null ? null : _mkdir, icon: const Icon(Icons.create_new_folder_outlined)),
            IconButton(tooltip: 'Upload', onPressed: fs == null ? null : _upload, icon: const Icon(Icons.upload_rounded)),
            PopupMenuButton<String>(
              tooltip: 'More',
              onSelected: (v) => v == 'hidden' ? setState(() => showHidden = !showHidden) : _list(),
              itemBuilder: (_) => [
                PopupMenuItem(value: 'hidden', child: Text(showHidden ? 'Hide hidden files' : 'Show hidden files')),
                const PopupMenuItem(value: 'refresh', child: Text('Refresh')),
              ],
            ),
          ],
        ),
        body: Column(children: [
          SizedBox(
            height: 48,
            child: ListView(scrollDirection: Axis.horizontal, padding: const EdgeInsets.symmetric(horizontal: Gap.md), children: [
              for (final (i, (label, p)) in RemotePath.crumbs(path).indexed) ...[
                if (i > 1) Icon(Icons.chevron_right_rounded, size: 18, color: c.onSurfaceVariant),
                TextButton(onPressed: loading ? null : () => _list(p), child: Text(label, style: const TextStyle(fontFamily: 'JetBrainsMono'))),
              ],
            ]),
          ),
          if (loading) const LinearProgressIndicator(minHeight: 2) else const SizedBox(height: 2),
          if (error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.md, Gap.sm, 0),
              child: Row(children: [
                Expanded(child: Text(error!, style: t.bodyMedium?.copyWith(color: c.error))),
                if (fs != null) TextButton(onPressed: loading ? null : () => _list(), child: const Text('Try again')),
              ]),
            ),
          if (left.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.sm, Gap.sm, 0),
              child: Row(children: [
                Icon(Icons.cleaning_services_outlined, size: 18, color: c.onSurfaceVariant),
                const SizedBox(width: Gap.sm),
                Expanded(
                  child: Text(
                    '${left.length} unfinished ${left.length == 1 ? 'upload' : 'uploads'} from this app ${left.length == 1 ? 'is' : 'are'} taking space here (${_size(left.fold<int>(0, (a, e) => a + (e.size ?? 0)))}).',
                    style: t.bodySmall?.copyWith(color: c.onSurfaceVariant),
                  ),
                ),
                TextButton(onPressed: () => _removePartials(left), child: const Text('Remove')),
              ]),
            ),
          if (!loading && error == null && entries != null && visible.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(Gap.lg, Gap.lg, Gap.lg, 0),
              child: Text(entries!.isEmpty ? 'This folder is empty.' : 'Only hidden files here (⋮ › Show hidden files).', style: t.bodyMedium?.copyWith(color: c.onSurfaceVariant)),
            ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _list,
              child: ListView.builder(
                itemCount: visible.length + (path == '/' ? 0 : 1),
                itemBuilder: (context, i) {
                  if (path != '/' && i == 0) {
                    return ListTile(leading: const Icon(Icons.arrow_upward_rounded), title: const Text('..'), onTap: () => _list(RemotePath.parent(path)));
                  }
                  final e = visible[i - (path == '/' ? 0 : 1)];
                  return ListTile(
                    leading: Icon(e.isDir ? Icons.folder_rounded : (e.isLink ? Icons.link_rounded : Icons.insert_drive_file_outlined), color: e.isDir ? c.primary : c.onSurfaceVariant),
                    title: Text(e.name, style: const TextStyle(fontFamily: 'JetBrainsMono', fontSize: 14), overflow: TextOverflow.ellipsis),
                    subtitle: e.isDir ? null : Text(_size(e.size)),
                    // A folder opens; a file only shows actions. Nothing remote is opened or run.
                    onTap: () => e.isDir ? _list(RemotePath.join(path, e.name)) : _actions(e),
                    onLongPress: () => _actions(e),
                    trailing: IconButton(tooltip: 'Actions for ${e.name}', onPressed: () => _actions(e), icon: const Icon(Icons.more_vert_rounded)),
                  );
                },
              ),
            ),
          ),
          if (transfers.list.isNotEmpty) _TransferPanel(transfers: transfers),
        ]),
      ),
    );
  }
}

class _TransferPanel extends StatelessWidget {
  const _TransferPanel({required this.transfers});
  final Transfers transfers;
  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final c = Theme.of(context).colorScheme;
    return Material(
      color: c.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 200),
          child: ListView(shrinkWrap: true, padding: const EdgeInsets.symmetric(vertical: Gap.xs), children: [
            Row(children: [
              const SizedBox(width: Gap.lg),
              Expanded(child: Text('Transfers', style: t.labelLarge)),
              if (!transfers.busy) TextButton(onPressed: transfers.clearFinished, child: const Text('Clear')),
            ]),
            for (final x in transfers.list)
              ListTile(
                dense: true,
                leading: Icon(x.upload ? Icons.upload_rounded : Icons.download_rounded),
                title: Text(x.name, overflow: TextOverflow.ellipsis),
                subtitle: switch (x.state) {
                  TransferState.running => LinearProgressIndicator(value: x.fraction),
                  TransferState.done => Text(x.upload ? 'Uploaded' : 'Ready to save'),
                  TransferState.cancelled => const Text('Cancelled; partial file removed'),
                  TransferState.failed => Text(x.error ?? 'Failed', style: TextStyle(color: c.error)),
                },
                trailing: x.state == TransferState.running ? IconButton(tooltip: 'Cancel ${x.name}', onPressed: x.cancel.cancel, icon: const Icon(Icons.close_rounded)) : null,
              ),
          ]),
        ),
      ),
    );
  }
}
