import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models.dart';

class PreviewInteraction {
  const PreviewInteraction({this.drafts=const [],this.decision});
  final List<String> drafts;
  final String? decision;
}
class PreviewInteractions extends StateNotifier<Map<String,PreviewInteraction>> {
  PreviewInteractions():super(const {});
  bool addDraft(String id,String input){
    final value=input.trim();
    if(!previewSessions.any((s)=>s.id==id)||value.isEmpty||value.length>2000)return false;
    final current=state[id]??const PreviewInteraction();
    if(current.drafts.length>=20)return false;
    state={...state,id:PreviewInteraction(drafts:List.unmodifiable([...current.drafts,value]),decision:current.decision)};
    return true;
  }
  void decide(String id,String decision){
    if(!previewSessions.any((s)=>s.id==id&&s.status=='Needs input')||!['Approved in preview','Denied in preview'].contains(decision))return;
    final current=state[id]??const PreviewInteraction();
    if(current.decision!=null)return;
    state={...state,id:PreviewInteraction(drafts:current.drafts,decision:decision)};
  }
  void reset()=>state=const {};
}
final previewInteractionsProvider=StateNotifierProvider<PreviewInteractions,Map<String,PreviewInteraction>>((ref)=>PreviewInteractions());
