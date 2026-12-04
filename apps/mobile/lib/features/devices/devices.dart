import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../core/state.dart';
import '../../core/models.dart';
import '../../shared/components.dart';
import '../sessions/observed_session_card.dart';
import '../approvals/approval_widgets.dart';
import '../remote/remote_widgets.dart';
import '../sessions/observed_sessions.dart';
import 'secure_pairing.dart';
import '../ssh/hosts/pc_ssh_section.dart';
import '../desk/pc_desk_section.dart';

enum _DeviceFilter{all,online,offline}

/// Short per-device session summary from fresh observations only, e.g.
/// `2 running · 1 waiting · 2 idle`. Empty when nothing is reported.
String sessionSummary(Device d){
  int n(bool Function(ObservedSession) f)=>d.sessions.where(f).length;
  final running=n((s)=>s.observed&&s.status=='running');
  final waiting=n((s)=>s.waiting);
  final idle=n((s)=>s.observed&&s.status=='idle');
  final other=d.sessions.length-running-waiting-idle;
  return [
    if(running>0)'$running running',
    if(waiting>0)'$waiting waiting',
    if(idle>0)'$idle idle',
    if(other>0)'$other other',
  ].join(' · ');
}

List<String> foundTools(Device d)=>[for(final e in d.providers.entries) if(e.value) e.key=='claude-code'?'Claude Code':e.key=='codex'?'Codex':e.key];

class DevicesPage extends ConsumerStatefulWidget {
  const DevicesPage({super.key});
  @override
  ConsumerState<DevicesPage> createState()=>_DevicesPageState();
}
class _DevicesPageState extends ConsumerState<DevicesPage> {
  _DeviceFilter filter=_DeviceFilter.all;
  String query='';
  bool matches(Device d,_DeviceFilter f)=>(f==_DeviceFilter.all||(f==_DeviceFilter.online&&d.online)||(f==_DeviceFilter.offline&&!d.online))&&d.name.toLowerCase().contains(query.toLowerCase());
  @override
  Widget build(BuildContext context) {
    final config=ref.watch(configProvider);
    final data=ref.watch(devicesProvider);
    final list=data.valueOrNull??[];
    final online=list.where((d)=>d.online).length;
    // Online machines first, then by name, so the ones that matter lead.
    final shown=list.where((d)=>matches(d,filter)).toList()..sort((a,b)=>a.online!=b.online?(a.online?-1:1):a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return PageFrame(title:'PCs',subtitle:'',
      onRefresh:() async {if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      actions:[IconButton(tooltip:'Add a PC',onPressed:()=>context.push('/onboarding'),icon:const Icon(Icons.add_rounded))],
      children:[
        if(config==null) EmptyPanel(icon:Icons.devices_outlined,title:'This phone is not paired',message:'Run Pygg Sync on your PC, then pair this phone with a QR or one-time code.',action:FilledButton(onPressed:()=>context.push('/onboarding'),child:const Text('Get started'))),
        if(config!=null && data.isLoading&&!data.hasValue) const Center(child:Padding(padding:EdgeInsets.all(24),child:CircularProgressIndicator())),
        if(config!=null && data.hasError) EmptyPanel(icon:Icons.cloud_off,title:'Unable to load devices',message:'Check your connection settings.',action:OutlinedButton(onPressed:()=>ref.invalidate(devicesProvider),child:const Text('Retry'))),
        if(config!=null && data.hasValue && !data.hasError)...[
          // Overview line: one number that answers "are my PCs up?".
          Row(crossAxisAlignment:CrossAxisAlignment.baseline,textBaseline:TextBaseline.alphabetic,children:[
            RollingNumber('$online',style:mono(t.headlineMedium)?.copyWith(fontWeight:FontWeight.w500,color:online>0?c.primary:c.onSurfaceVariant)),
            Text('/${list.length}',style:mono(t.titleMedium)?.copyWith(color:c.onSurfaceVariant)),
            const SizedBox(width:Gap.sm),
            Text(list.length==1?'PC online':'PCs online',style:t.titleMedium),
          ]),
          const SizedBox(height:Gap.xs),
          Text('Latest relay snapshot',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
          const SizedBox(height:Gap.md),
          if(list.length>4)...[
            SearchBar(hintText:'Search PCs',leading:const Icon(Icons.search_rounded),elevation:const WidgetStatePropertyAll(0),onChanged:(v)=>setState(()=>query=v)),
            const SizedBox(height:Gap.sm),
          ],
          if(list.length>1) SizedBox(height:48,child:ListView(scrollDirection:Axis.horizontal,clipBehavior:Clip.none,children:[
            for(final f in _DeviceFilter.values) Padding(padding:const EdgeInsets.only(right:Gap.sm),child:FilterChip(
              showCheckmark:false,selected:filter==f,
              label:Text('${switch(f){_DeviceFilter.all=>'All',_DeviceFilter.online=>'Online',_DeviceFilter.offline=>'Offline'}} · ${list.where((d)=>matches(d,f)).length}'),
              onSelected:(_){HapticFeedback.selectionClick();setState(()=>filter=f);})),
          ])),
          const SizedBox(height:Gap.sm),
          if(list.isEmpty) EmptyPanel(icon:Icons.computer_outlined,title:'No PCs registered yet',message:'Install Pygg Sync on a PC and connect it to this relay.',action:OutlinedButton(onPressed:()=>context.push('/onboarding'),child:const Text('How to add a PC'))),
          if(list.isNotEmpty&&shown.isEmpty) const EmptyPanel(icon:Icons.search_off,title:'No matching PCs',message:'Change the search or filter.'),
          for(final (i,d) in shown.indexed) EnterStagger(index:i,child:DeviceCard(device:d)),
        ],
        Padding(padding:const EdgeInsets.only(top:Gap.md,bottom:Gap.xl),child:Text('Refreshes while open; pull to refresh. To remove this phone, ask the relay administrator to revoke its viewer.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
      ]);
  }
}

/// One PC: name, OS and tools found, online state, and what its agents are
/// doing right now.
class DeviceCard extends StatelessWidget {
  const DeviceCard({super.key,required this.device});
  final Device device;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final tools=foundTools(device);
    final summary=sessionSummary(device);
    final waiting=device.sessions.any((s)=>s.waiting);
    return Panel(padding:EdgeInsets.zero,accent:waiting?c.tertiary:null,child:InkWell(
      onTap:()=>Navigator.of(context,rootNavigator:true).push(MaterialPageRoute<void>(builder:(_)=>DeviceDetailPage(deviceId:device.id))),
      child:Padding(padding:const EdgeInsets.all(Gap.lg),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
        Row(children:[
          IconBadge(icon:Icons.computer_rounded,size:40,color:device.online?c.primary:c.onSurfaceVariant),
          const SizedBox(width:Gap.md),
          Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Text(device.name,style:t.titleSmall?.copyWith(fontSize:15),maxLines:1,overflow:TextOverflow.ellipsis),
            const SizedBox(height:2),
            Text([platformLabel(device.platform),...tools].join(' · '),style:t.bodySmall?.copyWith(color:c.onSurfaceVariant),maxLines:1,overflow:TextOverflow.ellipsis),
          ])),
          const SizedBox(width:Gap.sm),
          StatusPill(device.online?'Online':'Offline',active:device.online,live:device.online),
        ]),
        const SizedBox(height:Gap.md),
        const Divider(),
        const SizedBox(height:Gap.md),
        Row(children:[
          Expanded(child:Text(summary.isEmpty?'No agent sessions reported':summary,style:summary.isEmpty?t.bodySmall?.copyWith(color:c.onSurfaceVariant):mono(t.bodySmall)?.copyWith(color:waiting?c.tertiary:c.onSurface),maxLines:1,overflow:TextOverflow.ellipsis)),
          const SizedBox(width:Gap.sm),
          Text(device.lastSeen==null?'Heartbeat unknown':device.online?'Seen ${clockTime(device.lastSeen!)}':'Last seen ${clockTime(device.lastSeen!)}',style:mono(t.labelSmall)?.copyWith(color:c.onSurfaceVariant)),
        ]),
      ]))));
  }
}

/// Full page for one PC: state, its agents, and what the agent found
/// installed. Watches the relay snapshot so it stays current while open.
class DeviceDetailPage extends ConsumerWidget {
  const DeviceDetailPage({super.key,required this.deviceId});
  final String deviceId;
  @override
  Widget build(BuildContext context,WidgetRef ref){
    final config=ref.watch(configProvider);
    final result=ref.watch(devicesProvider);
    Device? device;
    if(config!=null&&!result.hasError){
      for(final d in result.valueOrNull??<Device>[]){if(d.id==deviceId){device=d;break;}}
    }
    final d=device;
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return PageFrame(title:'PC',subtitle:'',
      onRefresh:()async{if(config!=null){try{ref.invalidate(devicesProvider);await ref.read(devicesProvider.future);}catch(_){}}},
      actions:[IconButton(tooltip:'Refresh',onPressed:config==null?null:(){HapticFeedback.lightImpact();ref.invalidate(devicesProvider);},icon:const Icon(Icons.refresh_rounded))],
      children:[
        if(result.isLoading&&!result.hasValue)const Center(child:Padding(padding:EdgeInsets.all(20),child:CircularProgressIndicator())),
        if(d==null)...[
          if(!result.isLoading||result.hasError)
            EmptyPanel(icon:Icons.cloud_off_outlined,title:'PC unavailable',message:config==null?'Reconnect to your relay in Settings.':result.hasError?'Unable to load the latest snapshot.':'This PC is no longer registered with the relay.'),
        ]else...[
          EnterStagger(index:0,child:Panel(padding:const EdgeInsets.all(Gap.lg+Gap.xs),child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
            StatusPill(d.online?'Online':'Offline',active:d.online,live:d.online),
            const SizedBox(height:Gap.md),
            Text(d.name,style:t.headlineSmall,maxLines:2,overflow:TextOverflow.ellipsis),
            const SizedBox(height:Gap.xs),
            Text(platformLabel(d.platform),style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
            const SizedBox(height:Gap.md),
            Text(d.lastSeen==null?'Last heartbeat unknown':'Last heartbeat ${formatTimestamp(d.lastSeen!)}',style:mono(t.bodySmall)?.copyWith(color:c.onSurfaceVariant)),
          ]))),
          Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:AwayTile(device:d)),
          PcDeskSection(device:d),
          PcSshSection(deviceId:d.id),
          const SectionLabel('Secure pairing'),
          SecurePairingPanel(deviceId:d.id,deviceName:d.name),
          const SectionLabel('Run on this PC'),
          RemoteControlSection(device:d),
          SectionLabel('Agents · ${d.sessions.length}'),
          if(d.sessions.isEmpty) EmptyPanel(icon:Icons.terminal_rounded,title:'No agent sessions reported',message:d.online?'Agents on this PC show up here once the collector reports them.':'This PC is offline, so its sessions are not being reported.'),
          for(final (i,r) in observedRows([d]).indexed) EnterStagger(index:i+1,child:ObservedSessionCard(device:d,session:r.$2)),
          const SectionLabel('Agent CLIs on PATH'),
          Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:Column(children:[
            if(d.providers.isEmpty) const FactRow(label:'Detected',value:null,missing:'Nothing reported',last:true),
            for(final (i,p) in d.providers.entries.indexed) FactRow(
              label:p.key=='claude-code'?'Claude Code':p.key=='codex'?'Codex':p.key,
              value:p.value?'Found':'Not found',
              trailing:Icon(p.value?Icons.check_rounded:Icons.remove_rounded,size:18,color:p.value?c.primary:c.onSurfaceVariant),
              last:i==d.providers.length-1),
            ])),
          const SectionLabel('Session collector'),
          Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:Column(children:[
            FactRow(label:'Status',value:!d.online?'Unavailable while offline':d.collectorEnabled==true?'Enabled':d.collectorEnabled==false?'Disabled':null),
            FactRow(label:'Sessions',value:'${d.sessions.length}',monospace:true,last:true),
          ])),
          SectionLabel('Installed tools · ${d.inventory.length}'),
          if(d.inventory.isEmpty) Padding(padding:const EdgeInsets.only(bottom:Gap.md),child:Text('No IDEs or extensions reported.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)))
          else Panel(padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.xs),child:Column(children:[
            for(final (i,item) in d.inventory.indexed) FactRow(label:item.label,value:const {'path':'On PATH','install_location':'Install folder','extension_directory':'Extension folder'}[item.source]??'Unknown source',last:i==d.inventory.length-1),
          ])),
          Padding(padding:const EdgeInsets.only(top:Gap.sm,bottom:Gap.xl),child:Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
            Icon(Icons.info_outline_rounded,size:16,color:c.onSurfaceVariant),const SizedBox(width:Gap.sm),
            Expanded(child:Text('Found tools are installation candidates. They do not confirm sign-in, hook setup or active sessions.',style:t.bodySmall?.copyWith(color:c.onSurfaceVariant))),
          ])),
        ],
      ]);
  }
}
