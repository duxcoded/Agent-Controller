import 'package:flutter_riverpod/flutter_riverpod.dart';

class PreviewTask {
  const PreviewTask({required this.id,required this.title,required this.provider,required this.project});
  final int id;
  final String title,provider,project;
}
class PreviewQueue {
  const PreviewQueue({required this.tasks,this.paused=false,this.nextId=4});
  final List<PreviewTask> tasks;
  final bool paused;
  final int nextId;
}
class PreviewQueueController extends StateNotifier<PreviewQueue> {
  PreviewQueueController():super(initial);
  static const initial=PreviewQueue(tasks:[
    PreviewTask(id:1,title:'Review code changes',provider:'Codex',project:'Studio API'),
    PreviewTask(id:2,title:'Run unit tests',provider:'Claude Code',project:'Studio API'),
    PreviewTask(id:3,title:'Summarize results',provider:'Codex',project:'Web client'),
  ]);
  void reset()=>state=initial;
  void togglePause()=>state=PreviewQueue(tasks:state.tasks,paused:!state.paused,nextId:state.nextId);
  void add(String title,String provider,String project){
    final clean=title.trim();
    if(clean.isEmpty||clean.length>160||!['Claude Code','Codex'].contains(provider)||project.trim().isEmpty)return;
    state=PreviewQueue(tasks:[...state.tasks,PreviewTask(id:state.nextId,title:clean,provider:provider,project:project.trim())],paused:state.paused,nextId:state.nextId+1);
  }
  void remove(int id)=>state=PreviewQueue(tasks:state.tasks.where((t)=>t.id!=id).toList(growable:false),paused:state.paused,nextId:state.nextId);
  void move(int id,int delta){
    final items=[...state.tasks];final from=items.indexWhere((t)=>t.id==id);final to=from+delta;
    if(from<0||to<0||to>=items.length)return;
    final item=items.removeAt(from);items.insert(to,item);
    state=PreviewQueue(tasks:items,paused:state.paused,nextId:state.nextId);
  }
}
final previewQueueProvider=StateNotifierProvider<PreviewQueueController,PreviewQueue>((ref)=>PreviewQueueController());
