import '../../core/models.dart';

typedef ObservedRow = (Device, ObservedSession);
enum SessionFilter { all, running, waiting, idle, finished, unknown }

List<ObservedRow> observedRows(Iterable<Device> devices) {
  final rows=<ObservedRow>[for(final device in devices) for(final session in device.sessions) (device,session)];
  int priority(ObservedSession s)=>s.waiting?0:s.status=='running'?1:s.freshness=='stale'?4:2;
  rows.sort((a,b){
    final order=priority(a.$2).compareTo(priority(b.$2));
    if(order!=0)return order;
    final timestamp=b.$2.lastObservedAt.compareTo(a.$2.lastObservedAt);
    if(timestamp!=0)return timestamp;
    final device=a.$1.id.compareTo(b.$1.id);
    return device!=0?device:a.$2.key.compareTo(b.$2.key);
  });
  return rows;
}
bool matchesObserved(ObservedRow row,{String query='',String? provider,SessionFilter filter=SessionFilter.all}){
  final (device,session)=row;
  if(provider!=null&&(session.provider??'unknown')!=provider)return false;
  final q=query.trim().toLowerCase();
  if(q.isNotEmpty&&!'${device.name} ${session.project??""} ${session.providerLabel} ${session.activity??""} ${session.host??""} ${session.key}'.toLowerCase().contains(q))return false;
  return switch(filter){
    SessionFilter.all=>true,
    SessionFilter.running=>session.status=='running'&&session.freshness=='observed',
    SessionFilter.waiting=>session.waiting,
    SessionFilter.idle=>session.status=='idle'&&session.freshness=='observed',
    SessionFilter.finished=>['completed','failed','interrupted','rate_limited'].contains(session.status)&&session.freshness=='observed',
    SessionFilter.unknown=>session.status=='unknown'||session.freshness=='stale',
  };
}
