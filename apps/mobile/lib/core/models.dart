import 'relay_clock.dart';
import 'demo_names.dart';
class Device {
  const Device({required this.id, required this.name, required this.online, required this.platform, required this.providers, this.lastSeen,this.inventory=const [],this.sessions=const [],this.collectorEnabled,this.quota,this.approvals=const [],this.away,this.remoteControl=false,this.remoteDesktop=false,this.workspaces=const [],this.managed=const [],this.commands=const [],this.quotas=const [],this.queues=const [],this.projects=const [],this.signed=false,this.trustedPhones,this.privacy='plain'});
  final String id, name, platform;
  final bool online;
  final DateTime? lastSeen;
  final Map<String,bool> providers;
  final List<IntegrationCandidate> inventory;
  final List<ObservedSession> sessions;
  final bool? collectorEnabled;
  final CodexQuota? quota;
  /// The PC requires signed commands from a phone paired face to face (docs/51 §4).
  final bool signed;
  /// With [signed]: short ids of the phones this PC trusts (first 8 bytes of
  /// SHA-256 of the phone's Ed25519 key, hex). Null from older PCs.
  final List<String>? trustedPhones;
  /// docs/51 step 4: 'plain', 'verified' (opened from the PC's signed box),
  /// or why the content is withheld: 'unverified', 'not_paired', 'not_trusted'.
  final String privacy;
  bool get withheld=>privacy=='unverified'||privacy=='not_paired'||privacy=='not_trusted';
  /// Pending Claude Code permission prompts this PC forwarded (Away on).
  final List<Approval> approvals;
  /// Away mode as the relay knows it; null when the relay or agent is too old.
  final AwayState? away;
  /// Remote control is on for this PC (enabled in the desktop app). Off or
  /// absent: no Run/Continue/Stop controls are shown.
  final bool remoteControl;
  /// Remote Desktop is switched on for this PC (signed PCs only: it comes from the verified box).
  final bool remoteDesktop;
  /// Folders the PC allows phone-started sessions in.
  final List<Workspace> workspaces;
  /// Claude Code sessions started from a phone ("managed"), at most four.
  final List<ManagedSession> managed;
  /// This phone's recent commands for this PC and their delivery state.
  final List<RemoteCommand> commands;
  /// Fresh usage samples per provider (Claude Code, Codex). Absent = unknown.
  final List<ProviderQuota> quotas;
  /// Task queues per allowed folder.
  final List<WorkspaceQueue> queues;
  /// Working folders the PC reports git changes and test results for.
  final List<Project> projects;
  Project? projectNamed(String? name){if(name==null)return null;for(final p in projects){if(p.name==name)return p;}return null;}
  Project? projectById(String id){for(final p in projects){if(p.projectId==id)return p;}return null;}
  ProviderQuota? quotaFor(String provider){for(final q in quotas){if(q.provider==provider)return q;}return null;}
  WorkspaceQueue? queueFor(String workspaceId){for(final q in queues){if(q.workspaceId==workspaceId)return q;}return null;}
  Workspace? workspace(String id){for(final w in workspaces){if(w.id==id)return w;}return null;}
  /// Pending approval for one session, if any.
  Approval? approvalFor(String sessionKey){for(final a in approvals){if(a.sessionKey==sessionKey)return a;}return null;}
  factory Device.fromJson(Map<String,dynamic> json) => Device(
    id: json['deviceId'] as String,
    name: demoPc(json['name'] as String),
    online: json['online'] == true,
    platform: json['platform'] as String,
    lastSeen: json['lastSeen'] is int ? DateTime.fromMillisecondsSinceEpoch(json['lastSeen'] as int).toLocal() : null,
    collectorEnabled:json['collectorEnabled'] as bool?,
    quota:CodexQuota.tryParse(json['quota']),
    signed:json['signed']==true,
    trustedPhones:_shortIds(json['trustedPhones']),
    privacy:json['privacy'] is String?json['privacy'] as String:'plain',
    sessions: (json['sessions'] as List? ?? const []).map((v)=>ObservedSession.fromJson(v as Map<String,dynamic>)).toList(growable:false),
    inventory: (json['inventory'] as List? ?? const []).map((v)=>IntegrationCandidate.fromJson(v as Map<String,dynamic>)).toList(growable:false),
    providers: {for (final p in json['providers'] as List) p['id'] as String: p['detected'] == true},
    approvals: [for(final v in (json['approvals'] is List?json['approvals'] as List:const [])) if(Approval.tryParse(v) case final a?) a],
    away: AwayState.tryParse(json['away']),
    remoteControl: json['remoteControl']==true,
    remoteDesktop: json['remoteDesktop']==true&&json['signed']==true&&json['privacy']=='verified',
    workspaces: [for(final v in (json['workspaces'] is List?json['workspaces'] as List:const []).take(20)) if(Workspace.tryParse(v) case final w?) w],
    managed: [for(final v in (json['managed'] is List?json['managed'] as List:const []).take(4)) if(ManagedSession.tryParse(v) case final m?) m],
    commands: [for(final v in (json['commands'] is List?json['commands'] as List:const []).take(32)) if(RemoteCommand.tryParse(v) case final c?) c],
    quotas: ProviderQuota.listFrom(json['quotas'],legacy:json['quota']),
    queues: [for(final v in (json['queues'] is List?json['queues'] as List:const []).take(20)) if(WorkspaceQueue.tryParse(v) case final q?) q],
    projects: [for(final v in (json['projects'] is List?json['projects'] as List:const []).take(10)) if(Project.tryParse(v) case final p?) p],
  );
}

/// One Claude Code permission prompt waiting for an answer from this phone.
/// Anything that does not match the relay contract is dropped, never shown.
/// One "Always allow" option a PC offers for an approval.
class RememberOption {
  const RememberOption(this.scope,this.label);
  /// "session" or "project".
  final String scope;
  /// Written by the PC ("npm test … · pygg-test"); shown as is.
  final String label;
  static List<RememberOption> listFrom(Object? v){
    if(v is! List||v.isEmpty||v.length>2)return const [];
    final out=<RememberOption>[];
    for(final o in v){
      if(o is! Map||(o['scope']!='session'&&o['scope']!='project'))return const [];
      final label=o['label'];
      if(label is! String||label.trim().isEmpty||label.length>160||label.contains(RegExp(r'[\x00-\x1f]')))return const [];
      if(out.any((x)=>x.scope==o['scope']))return const [];
      out.add(RememberOption(o['scope'] as String,demoText(label)));
    }
    return out;
  }
}

class Approval {
  const Approval({required this.approvalId,required this.sessionKey,required this.tool,required this.summary,required this.createdAt,required this.expiresAt,this.questions,this.provider,this.remember=const []});
  final String approvalId,sessionKey,tool,summary;
  /// "Always allow" options the PC offers (scope + the PC's own label).
  /// Empty when it offers none; never with questions.
  final List<RememberOption> remember;
  final DateTime createdAt,expiresAt;
  /// Claude Code AskUserQuestion: what Claude asks, answered by picking options.
  /// Null for ordinary tool permission requests.
  final List<ApprovalQuestion>? questions;
  bool get isQuestion=>questions!=null;
  /// Which agent asks (claude-code, codex, cursor, kiro, qwen…). Null on older relays.
  final String? provider;
  String get providerLabel=>provider==null?'Claude Code':providerDisplayName(provider!);
  static final _uuid=RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
  static final _key=RegExp(r'^[0-9a-f]{64}$');
  static Approval? tryParse(Object? v){
    if(v is! Map)return null;
    final id=v['approvalId'],key=v['sessionKey'],tool=v['tool'],summary=v['summary'],created=v['createdAt'],expires=v['expiresAt'];
    if(id is! String||!_uuid.hasMatch(id)||key is! String||!_key.hasMatch(key))return null;
    if(!ObservedSession.validActivity(tool)||summary is! String||summary.length>300)return null;
    if(created is! int||expires is! int||expires<=created)return null;
    List<ApprovalQuestion>? questions;
    if(tool=='AskUserQuestion'){
      // A question we cannot render faithfully is not shown; the PC asks instead.
      final raw=v['questions'];
      if(raw is! List||raw.isEmpty||raw.length>4)return null;
      final parsed=[for(final q in raw) ApprovalQuestion.tryParse(q)];
      if(parsed.any((q)=>q==null))return null;
      questions=parsed.cast<ApprovalQuestion>();
      if(questions.map((q)=>q.question).toSet().length!=questions.length)return null;
    }
    return Approval(approvalId:id,sessionKey:key,tool:tool as String,summary:demoText(summary),
      createdAt:DateTime.fromMillisecondsSinceEpoch(created).toLocal(),expiresAt:DateTime.fromMillisecondsSinceEpoch(expires).toLocal(),questions:questions,
      provider:v['provider'] is String&&RegExp(r'^[a-z0-9-]{1,32}$').hasMatch(v['provider'] as String)?v['provider'] as String:null,
      remember:questions!=null?const []:RememberOption.listFrom(v['remember']));
  }
  Duration remaining([DateTime? now])=>expiresAt.difference(now??RelayClock.now());
  bool expired([DateTime? now])=>remaining(now).isNegative;
}

class ApprovalQuestion {
  const ApprovalQuestion({required this.question,required this.header,required this.multiSelect,required this.options});
  final String question,header;
  final bool multiSelect;
  final List<QuestionOption> options;
  static ApprovalQuestion? tryParse(Object? v){
    if(v is! Map)return null;
    final q=v['question'],h=v['header']??'',multi=v['multiSelect'],opts=v['options'];
    if(q is! String||q.trim().isEmpty||q.length>200||h is! String||h.length>40||multi is! bool)return null;
    if(opts is! List||opts.isEmpty||opts.length>6)return null;
    final parsed=[for(final o in opts) QuestionOption.tryParse(o)];
    if(parsed.any((o)=>o==null))return null;
    final options=parsed.cast<QuestionOption>();
    if(options.map((o)=>o.label).toSet().length!=options.length)return null;
    return ApprovalQuestion(question:q,header:h,multiSelect:multi,options:options);
  }
  /// The answer string the relay expects: one label, or for multi-select the
  /// picked labels joined with ", " in option order.
  String answerFor(Set<String> picked)=>[for(final o in options) if(picked.contains(o.label)) o.label].join(', ');
}

class QuestionOption {
  const QuestionOption({required this.label,required this.description});
  final String label,description;
  static QuestionOption? tryParse(Object? v){
    if(v is! Map)return null;
    final l=v['label'],d=v['description']??'';
    if(l is! String||l.trim().isEmpty||l.length>60||l.contains(',')||d is! String||d.length>120)return null;
    return QuestionOption(label:l,description:d);
  }
}

final _uuidRe=RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');
final _keyRe=RegExp(r'^[0-9a-f]{64}$');
DateTime? _ms(Object? v)=>v is int?DateTime.fromMillisecondsSinceEpoch(v).toLocal():null;

class Workspace {
  const Workspace({required this.id,required this.name});
  final String id,name;
  static Workspace? tryParse(Object? v){
    if(v is! Map)return null;
    final id=v['id'],name=v['name'];
    if(id is! String||!RegExp(r'^[a-z0-9-]{1,64}$').hasMatch(id)||!ObservedSession.validProject(name))return null;
    return Workspace(id:id,name:demoProject(name as String));
  }
}

/// A Claude Code session the phone started on the PC.
class ManagedSession {
  const ManagedSession({required this.managedId,required this.workspaceId,required this.status,required this.lastMessage,required this.startedAt,required this.updatedAt,this.sessionKey,this.activity,this.agent='claude-code'});
  final String managedId,workspaceId,status,lastMessage;
  /// Which agent the PC runs for this: claude-code (the default) or codex.
  final String agent;
  final String? sessionKey,activity;
  final DateTime startedAt,updatedAt;
  static const statuses={'starting','running','waiting_approval','idle','failed','interrupted'};
  static ManagedSession? tryParse(Object? v){
    if(v is! Map)return null;
    final id=v['managedId'],ws=v['workspaceId'],key=v['sessionKey'],status=v['status'],act=v['activity'],msg=v['lastMessage']??'';
    final started=_ms(v['startedAt']),updated=_ms(v['updatedAt']);
    if(id is! String||!_uuidRe.hasMatch(id)||ws is! String||ws.isEmpty||ws.length>64)return null;
    if(key!=null&&(key is! String||!_keyRe.hasMatch(key)))return null;
    if(status is! String||!statuses.contains(status))return null;
    if(act!=null&&!ObservedSession.validActivity(act))return null;
    if(msg is! String||msg.length>3000||started==null||updated==null)return null;
    return ManagedSession(managedId:id,workspaceId:ws,sessionKey:key as String?,status:status,activity:act as String?,lastMessage:demoText(msg),startedAt:started,updatedAt:updated,agent:v['agent']=='codex'?'codex':'claude-code');
  }
  /// A new prompt is accepted only between turns.
  bool get canContinue=>const {'idle','failed','interrupted'}.contains(status);
  bool get canStop=>const {'starting','running','waiting_approval'}.contains(status);
  String get label=>const {'starting':'Starting','running':'Running','waiting_approval':'Waiting for approval','idle':'Done','failed':'Failed','interrupted':'Stopped'}[status]!;
}

class RemoteCommand {
  const RemoteCommand({required this.commandId,required this.type,required this.createdAt,required this.state,this.error,this.managedId});
  final String commandId,type,state;
  final String? error,managedId;
  final DateTime createdAt;
  static RemoteCommand? tryParse(Object? v){
    if(v is! Map)return null;
    final id=v['commandId'],type=v['type'],state=v['state'],err=v['error'],mid=v['managedId'];
    final created=_ms(v['createdAt']);
    if(id is! String||!_uuidRe.hasMatch(id)||!const {'start','prompt','stop','enqueue','cancel','move','pause','resume','diff','transcript','continue'}.contains(type)||created==null)return null;
    if(!const {'queued','delivered','done','failed','expired'}.contains(state))return null;
    if(err!=null&&(err is! String||err.length>64))return null;
    if(mid!=null&&(mid is! String||!_uuidRe.hasMatch(mid)))return null;
    return RemoteCommand(commandId:id,type:type as String,createdAt:created,state:state as String,error:err as String?,managedId:mid as String?);
  }
  bool get pending=>state=='queued'||state=='delivered';
  /// Plain-English reason for a failed command.
  String? get problem=>switch(error){
    null=>state=='expired'?'The PC did not pick this up within 2 minutes.':null,
    'disabled'=>'Remote control is off on the PC.',
    'unknown_workspace'=>'That folder is no longer allowed on the PC.',
    'unknown_session'=>'That session no longer exists on the PC.',
    'busy' when type=='continue'=>'Claude is still working in this session. Wait for it to finish.',
    'unknown_task'=>'That task already started or was removed.',
    'limit' when type=='enqueue'=>'This folder already has 20 tasks waiting.',
    'not_allowed'=>'This folder is not allowed for Remote control on the PC.',
    'busy'=>'Claude is still working on the previous prompt.',
    'limit'=>'The PC already runs the maximum of 4 sessions from the phone.',
    'expired'=>'The PC did not pick this up within 2 minutes.',
    _=>'The PC could not run this command.',
  };
}

/// One provider's account usage on one PC.
class ProviderQuota {
  const ProviderQuota({required this.provider,required this.observedAt,required this.ordinaryUsageAllowed,required this.windows});
  final String provider;
  final DateTime observedAt;
  final bool? ordinaryUsageAllowed;
  final List<QuotaWindow> windows;
  /// Agents whose account usage the PC can report.
  static const providers={'claude-code','codex','cursor','kiro','gemini-cli','qoder','qwen-code','grok','kimi','droid','kilo-code','opencode'};
  String get label=>providerDisplayName(provider);
  /// Readings can be hours old (they stay on the relay for up to 6 h).
  bool get recent{final age=RelayClock.now().difference(observedAt);return age>=const Duration(seconds:-30)&&age<const Duration(minutes:15);}
  static ProviderQuota? tryParse(Object? v){
    if(v is! Map||!providers.contains(v['provider']))return null;
    final q=CodexQuota.tryParse(v);
    if(q==null)return null;
    return ProviderQuota(provider:v['provider'] as String,observedAt:q.observedAt,ordinaryUsageAllowed:q.ordinaryUsageAllowed,windows:q.windows);
  }
  /// `quotas` from newer relays; otherwise the old Codex-only `quota`,
  /// which older relays send even when stale, so it must still be fresh.
  static List<ProviderQuota> listFrom(Object? quotas,{Object? legacy}){
    if(quotas is List){
      final out=<ProviderQuota>[];
      for(final v in quotas.take(12)){
        final q=tryParse(v);
        if(q!=null&&!out.any((o)=>o.provider==q.provider))out.add(q);
      }
      return out;
    }
    final old=CodexQuota.tryParse(legacy);
    if(old==null||!old.fresh)return const [];
    return [ProviderQuota(provider:'codex',observedAt:old.observedAt,ordinaryUsageAllowed:old.ordinaryUsageAllowed,windows:old.windows)];
  }
}

/// A folder's task queue: tasks run one after another in one continuing
/// Claude Code session.
class WorkspaceQueue {
  const WorkspaceQueue({required this.workspaceId,required this.paused,required this.tasks,this.reason,this.resumeAt});
  final String workspaceId;
  final bool paused;
  final String? reason;
  final DateTime? resumeAt;
  final List<QueueTask> tasks;
  static const reasons={'failed','interrupted','agent_restarted','rate_limited','user'};
  static WorkspaceQueue? tryParse(Object? v){
    if(v is! Map)return null;
    final ws=v['workspaceId'],paused=v['paused'],reason=v['reason'],tasks=v['tasks'];
    if(ws is! String||ws.isEmpty||ws.length>64||paused is! bool||tasks is! List)return null;
    if(reason!=null&&!reasons.contains(reason))return null;
    final parsed=[for(final t in tasks.take(20)) if(QueueTask.tryParse(t) case final q?) q]..sort(_order);
    return WorkspaceQueue(workspaceId:ws,paused:paused,reason:reason as String?,resumeAt:_ms(v['resumeAt']),tasks:parsed);
  }
  /// History first (oldest first), then the running task, then waiting
  /// tasks in queue order. Positions only mean something for waiting tasks.
  static int _order(QueueTask a,QueueTask b){
    int rank(QueueTask t)=>t.state=='queued'?2:t.state=='running'?1:0;
    final r=rank(a).compareTo(rank(b));
    if(r!=0)return r;
    return rank(a)==2?a.position.compareTo(b.position):a.createdAt.compareTo(b.createdAt);
  }
  List<QueueTask> get queued=>[for(final t in tasks) if(t.state=='queued') t];
  QueueTask? get running{for(final t in tasks){if(t.state=='running')return t;}return null;}
  /// Why the queue is paused, in plain words.
  String? get pauseText=>!paused?null:switch(reason){
    'failed'=>'Paused because a task failed.',
    'interrupted'=>'Paused because a task was stopped.',
    'agent_restarted'=>'Paused because Pygg Sync on the PC restarted.',
    'rate_limited'=>'Paused by the Claude usage limit.',
    'user'=>'Paused.',
    _=>'Paused.',
  };
}

class QueueTask {
  const QueueTask({required this.taskId,required this.position,required this.state,required this.preview,required this.createdAt,required this.updatedAt});
  final String taskId,state,preview;
  final int position;
  final DateTime createdAt,updatedAt;
  static const states={'queued','running','done','failed','interrupted','cancelled'};
  static QueueTask? tryParse(Object? v){
    if(v is! Map)return null;
    final id=v['taskId'],pos=v['position'],state=v['state'],preview=v['preview']??'';
    final created=_ms(v['createdAt']),updated=_ms(v['updatedAt']);
    if(id is! String||!_uuidRe.hasMatch(id)||pos is! int||pos<0||!states.contains(state))return null;
    if(preview is! String||preview.length>200||created==null||updated==null)return null;
    return QueueTask(taskId:id,position:pos,state:state as String,preview:demoText(preview),createdAt:created,updatedAt:updated);
  }
  String get label=>const {'queued':'Queued','running':'Running','done':'Done','failed':'Failed','interrupted':'Stopped','cancelled':'Cancelled'}[state]!;
}

int? _count(Object? v)=>v is int&&v>=0?v:null;

/// A project folder on the PC: git branch and changes, and the last test or
/// build result Claude ran there. `branch` null means not a git repository.
class Project {
  const Project({required this.projectId,required this.name,required this.files,required this.moreFiles,required this.updatedAt,this.branch,this.ahead,this.behind,this.lastCheck});
  final String projectId,name;
  final String? branch;
  final int? ahead,behind;
  final List<ChangedFile> files;
  final int moreFiles;
  final CheckResult? lastCheck;
  final DateTime updatedAt;
  static Project? tryParse(Object? v){
    if(v is! Map)return null;
    final id=v['projectId'],name=v['name'],branch=v['branch'],files=v['files']??const [],more=v['moreFiles']??0,updated=_ms(v['updatedAt']);
    if(id is! String||!RegExp(r'^[0-9a-f]{16}$').hasMatch(id)||!ObservedSession.validProject(name)||updated==null)return null;
    if(branch!=null&&(branch is! String||branch.isEmpty||branch.length>200))return null;
    if(files is! List||more is! int||more<0)return null;
    final parsed=[for(final f in files.take(20)) if(ChangedFile.tryParse(f) case final c?) c];
    final check=v['lastCheck']==null?null:CheckResult.tryParse(v['lastCheck']);
    return Project(projectId:id,name:demoProject(name as String),branch:demoBranch(branch as String?),ahead:_count(v['ahead']),behind:_count(v['behind']),
      files:parsed,moreFiles:more,lastCheck:check,updatedAt:updated);
  }
  bool get isGit=>branch!=null;
  int get changedCount=>files.length+moreFiles;
  /// Lines added/removed across the listed (non-binary) files.
  int get added=>files.fold(0,(n,f)=>n+(f.added??0));
  int get deleted=>files.fold(0,(n,f)=>n+(f.deleted??0));
}

class ChangedFile {
  const ChangedFile({required this.path,required this.status,this.added,this.deleted});
  final String path,status;
  /// Null for binary files.
  final int? added,deleted;
  static ChangedFile? tryParse(Object? v){
    if(v is! Map)return null;
    final path=v['path'],status=v['status'];
    if(path is! String||path.isEmpty||path.length>200||path.contains('\\')||path.startsWith('/')||path.split('/').contains('..'))return null;
    if(!const {'M','A','D','R','?'}.contains(status))return null;
    return ChangedFile(path:path,status:status as String,added:_count(v['added']),deleted:_count(v['deleted']));
  }
  bool get binary=>added==null&&deleted==null;
  String get statusLabel=>const {'M':'Modified','A':'Added','D':'Deleted','R':'Renamed','?':'Untracked'}[status]!;
}

/// The last test or build run the PC saw in a project.
class CheckResult {
  const CheckResult({required this.kind,required this.tool,required this.ok,required this.at,this.passed,this.failed});
  final String kind,tool;
  final bool ok;
  final int? passed,failed;
  final DateTime at;
  static CheckResult? tryParse(Object? v){
    if(v is! Map)return null;
    final kind=v['kind'],tool=v['tool'],ok=v['ok'],at=_ms(v['at']);
    if(!const {'test','build'}.contains(kind)||tool is! String||!RegExp(r'^[A-Za-z0-9_.+-]{1,32}$').hasMatch(tool)||ok is! bool||at==null)return null;
    return CheckResult(kind:kind as String,tool:tool,ok:ok,at:at,passed:_count(v['passed']),failed:_count(v['failed']));
  }
  /// "57 passed", "2 failed", "Build passed", "Tests failed".
  String get summary{
    if(kind=='build')return ok?'Build passed':'Build failed';
    if(!ok)return failed!=null&&failed!>0?'$failed failed':'Tests failed';
    return passed!=null?'$passed passed':'Tests passed';
  }
}

class AwayState {
  const AwayState({required this.on,this.changedAt});
  final bool on;
  final DateTime? changedAt;
  static AwayState? tryParse(Object? v){
    if(v is! Map||v['on'] is! bool)return null;
    final c=v['changedAt'];
    return AwayState(on:v['on'] as bool,changedAt:c is int?DateTime.fromMillisecondsSinceEpoch(c).toLocal():null);
  }
}
class RelayConfig {
  const RelayConfig(this.url, this.token);
  final String url, token;
}
class SessionPreview {
  const SessionPreview(this.id,this.provider,this.project,this.task,this.status,this.elapsed);
  final String id,provider,project,task,status,elapsed;
}
const previewSessions = [
  SessionPreview('sample-1','Claude Code','Studio API','Implement authentication','Running','18m 24s'),
  SessionPreview('sample-2','Codex','Web client','Review database migration','Needs input','4m waiting'),
  SessionPreview('sample-3','Claude Code','Mobile','Refine navigation states','Completed','12m'),
];

class IntegrationCandidate {
  const IntegrationCandidate({required this.id,required this.host,required this.source});
  final String id,host,source;
  factory IntegrationCandidate.fromJson(Map<String,dynamic> json)=>IntegrationCandidate(id:json['id'] as String,host:json['host'] as String,source:json['source'] as String);
  String get label=>const {'vscode':'VS Code','vscode-insiders':'VS Code Insiders','cursor':'Cursor','windsurf':'Windsurf','antigravity':'Antigravity','kiro':'Kiro','jetbrains':'JetBrains','claude-code':'Claude Code','codex':'Codex','github-copilot':'GitHub Copilot','cline':'Cline','roo-code':'Roo Code','continue':'Continue','opencode':'OpenCode','gemini-cli':'Gemini CLI','qwen-code':'Qwen Code','droid':'Factory Droid','grok':'Grok','qoder':'Qoder','kimi':'Kimi Code','kilo-code':'Kilo Code','pi':'Pi','amp':'Amp','aider':'Aider','goose':'Goose','augment':'Augment','junie':'Junie'}[id]??id;
  String get evidence=>const {'path':'Executable candidate on PATH','install_location':'Known install location','extension_directory':'Extension directory candidate'}[source]??'Unknown source';
}

class ObservedSession {
  const ObservedSession({required this.key,required this.status,required this.lastKnownStatus,required this.freshness,required this.lastObservedAt,required this.source,required this.pendingCount,this.provider,this.host,this.project,this.activity,this.lastReply,this.canContinue=false});
  final String key,status,lastKnownStatus,freshness,source;
  final String? provider,host;
  /// Working folder name only (never a path), reported by newer agents.
  final String? project;
  /// Latest tool name (e.g. "Edit", "mcp:github"), reported by newer agents.
  final String? activity;
  /// Start of Claude's last reply (Claude Code only, secrets masked).
  final String? lastReply;
  /// The PC lets this phone send the next prompt in this session.
  final bool canContinue;
  final DateTime lastObservedAt;
  final int pendingCount;
  factory ObservedSession.fromJson(Map<String,dynamic> json)=>ObservedSession(
    key:json['sessionKey'] as String,status:json['status'] as String,lastKnownStatus:json['lastKnownStatus'] as String,
    freshness:json['freshness'] as String,lastObservedAt:DateTime.fromMillisecondsSinceEpoch(json['lastObservedAt'] as int).toLocal(),
    source:json['source'] as String,pendingCount:json['pendingCount'] as int,provider:json['provider'] as String?,host:json['host'] as String?,
    project:validProject(json['project'])?demoProject(json['project'] as String):null,
    activity:validActivity(json['activity'])?json['activity'] as String:null,
    lastReply:json['lastReply'] is String&&(json['lastReply'] as String).trim().isNotEmpty&&(json['lastReply'] as String).length<=300?demoReply((json['lastReply'] as String).trim()):null,
    canContinue:json['canContinue']==true,
  );
  /// Mirrors packages/protocol validProject: non-blank, at most 64 characters,
  /// no control characters and no path separators. Anything else is dropped.
  static bool validProject(Object? v)=>v is String&&v.trim().isNotEmpty&&v.length<=64&&!v.runes.any((c)=>c<32||c==127||c==0x2f||c==0x5c);
  /// Mirrors packages/protocol validActivity.
  static bool validActivity(Object? v)=>v is String&&RegExp(r'^[A-Za-z0-9_.:-]{1,64}$').hasMatch(v);
  /// Project folder when reported, otherwise the provider name.
  String get title=>project??providerLabel;
  bool get observed=>freshness=='observed';
  /// "Using Edit" only while a fresh observation says the session is running.
  String? get activityLabel=>observed&&status=='running'&&activity!=null?'Using $activity':null;
  /// Settled states where the last observation time means "last active".
  bool get settled=>observed&&const {'idle','waiting_approval','waiting_input','failed','interrupted','rate_limited','completed'}.contains(status);
  String get providerLabel=>provider==null?'Unidentified provider':providerDisplayName(provider!);
  bool get waiting=>freshness=='observed'&&['waiting_approval','waiting_input'].contains(status);
  /// The agent died mid-turn (crash, killed, quit on an error) and the PC can
  /// resume it: a reply from this phone continues it. The PC only reports
  /// such a session when it can be continued.
  bool get resumable=>observed&&status=='interrupted'&&canContinue;
  static const resumeHint='Stopped before it finished. Send a message to continue.';
  String get label=>const {'running':'Running','waiting_approval':'Waiting for approval','waiting_input':'Waiting for input','idle':'Idle','completed':'Completed','failed':'Failed','interrupted':'Interrupted','rate_limited':'Rate limited','discovered':'Discovered','starting':'Starting','unknown':'Unknown'}[status]??'Unknown';
}

class QuotaWindow{
  const QuotaWindow(this.slot,this.usedPercent,this.windowMinutes,this.resetsAt);
  final String slot;
  final int usedPercent;
  final int? windowMinutes;
  final DateTime? resetsAt;
  factory QuotaWindow.fromJson(Map<String,dynamic> v)=>tryParse(v)??(throw const FormatException('Invalid quota window'));
  static const slots={'primary','secondary','five_hour','seven_day','daily','weekly','monthly','credits'};
  static QuotaWindow? tryParse(Object? v){
    if(v is! Map)return null;
    final slot=v['slot'],used=v['usedPercent'],mins=v['windowMinutes'],reset=v['resetsAt'];
    if(slot is! String||!slots.contains(slot)||used is! int||used<0||used>1000)return null;
    if(mins!=null&&(mins is! int||mins<1))return null;
    if(reset!=null&&(reset is! int||reset<0))return null;
    // Seconds on older relays, milliseconds on newer ones.
    final r=reset as int?;
    return QuotaWindow(slot,used,mins as int?,r==null?null:DateTime.fromMillisecondsSinceEpoch(r<100000000000?r*1000:r).toLocal());
  }
  String get label{
    // Calendar slots name themselves; their length in minutes varies.
    switch(slot){case 'daily':return 'Daily window';case 'weekly':return 'Weekly window';case 'monthly':return 'Monthly window';case 'credits':return 'Credits';}
    final m=windowMinutes;
    if(m==null)return switch(slot){'five_hour'=>'5-hour window','seven_day'=>'7-day window','primary'=>'Primary window (duration unknown)',_=>'Secondary window (duration unknown)'};
    if(m%1440==0)return '${m~/1440}-day window';
    if(m%60==0)return '${m~/60}-hour window';
    return '$m-minute window';
  }
}
class CodexQuota{
  const CodexQuota(this.observedAt,this.ordinaryUsageAllowed,this.windows);
  final DateTime observedAt;
  final bool? ordinaryUsageAllowed;
  final List<QuotaWindow> windows;
  factory CodexQuota.fromJson(Map<String,dynamic> v)=>tryParse(v)??(throw const FormatException('Invalid quota'));
  static CodexQuota? tryParse(Object? v){
    if(v is! Map||v['observedAt'] is! int||v['windows'] is! List)return null;
    final allowed=v['ordinaryUsageAllowed'];
    if(allowed!=null&&allowed is! bool)return null;
    final windows=[for(final w in v['windows'] as List) QuotaWindow.tryParse(w)];
    if(windows.any((w)=>w==null))return null;
    return CodexQuota(DateTime.fromMillisecondsSinceEpoch(v['observedAt'] as int).toLocal(),allowed as bool?,windows.cast<QuotaWindow>());
  }
  bool get fresh{final age=RelayClock.now().difference(observedAt);return age>=const Duration(seconds:-30)&&age<const Duration(minutes:15);}
}

/// Display name for an agent id, e.g. `claude-code` -> `Claude Code`.
String providerDisplayName(String provider)=>const {'claude-code':'Claude Code','cursor':'Cursor','github-copilot':'GitHub Copilot','codex':'Codex','windsurf':'Windsurf','kiro':'Kiro','antigravity':'Antigravity','cline':'Cline','opencode':'OpenCode','gemini-cli':'Gemini CLI','qwen-code':'Qwen Code','droid':'Factory Droid','grok':'Grok','qoder':'Qoder','kimi':'Kimi Code','kilo-code':'Kilo Code','pi':'Pi','amp':'Amp','aider':'Aider','goose':'Goose','augment':'Augment','junie':'Junie'}[provider]??provider;

List<String>? _shortIds(Object? v){
  if(v is! List||v.length>10)return null;
  final ids=[for(final x in v) if(x is String&&RegExp(r'^[0-9a-f]{16}$').hasMatch(x)) x];
  return ids.length==v.length?List.unmodifiable(ids):null;
}

/// A tool name as people read it: MCP tools ("mcp:ccd_turn",
/// "mcp__github__create_issue") become "ccd_turn (MCP)", "create_issue (github)".
String toolName(String raw){
  final dunder=RegExp(r'^mcp__([^_]+(?:_[^_]+)*?)__(.+)$').firstMatch(raw);
  if(dunder!=null)return '${dunder[2]} (${dunder[1]})';
  if(raw.startsWith('mcp:'))return '${raw.substring(4)} (MCP)';
  return raw;
}
