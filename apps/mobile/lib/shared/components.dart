import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter/services.dart';
import 'package:flutter_animate/flutter_animate.dart';
import '../core/theme.dart' show monoFamily;
import 'sync_mascot.dart';
export 'sync_mascot.dart';

/// Monospace for data: counts, IDs, tool names, times. Never for prose.
/// Ligatures are off so code shows exactly as written (`=>` stays two characters).
TextStyle? mono(TextStyle? base)=>base?.copyWith(fontFamily:monoFamily,fontFeatures:const [FontFeature.tabularFigures(),FontFeature.disable('calt'),FontFeature.disable('liga')],letterSpacing:0);

/// Spacing scale (8-point grid). Use these instead of ad-hoc values.
abstract final class Gap {
  static const double xs=4, sm=8, md=12, lg=16, xl=24, xxl=32;
}

/// Page shell: compact pinned app bar, optional subtitle, refresh and a
/// width-capped column of content.
class PageFrame extends StatelessWidget {
  const PageFrame({super.key,required this.title,required this.subtitle,required this.children,this.actions,this.onRefresh,this.showAppBar=true,this.header,this.headerColor});
  final String title,subtitle;
  /// Replaces the app bar with a full-bleed block (the Home status band).
  final Widget? header;
  /// Background behind the status bar while [header] is shown.
  final Color? headerColor;
  /// False when a parent (e.g. a tab view) already shows the app bar.
  final bool showAppBar;
  final List<Widget> children;
  final List<Widget>? actions;
  final Future<void> Function()? onRefresh;
  @override
  Widget build(BuildContext context) {
    final theme=Theme.of(context);
    final scroll=LayoutBuilder(builder:(context,box){
      final side=box.maxWidth>880?(box.maxWidth-880)/2+Gap.lg:Gap.lg;
      return CustomScrollView(physics:const AlwaysScrollableScrollPhysics(),slivers:[
        if(header!=null) SliverToBoxAdapter(child:header)
        else if(showAppBar) SliverAppBar(pinned:true,toolbarHeight:60,title:Text(title,style:theme.textTheme.titleLarge),actions:actions,backgroundColor:theme.colorScheme.surface,surfaceTintColor:Colors.transparent),
        SliverPadding(padding:EdgeInsets.fromLTRB(side,0,side,Gap.xxl+MediaQuery.paddingOf(context).bottom),sliver:SliverList.list(children:[
          SizedBox(height:header!=null?0:Gap.sm),
          if(subtitle.isNotEmpty) Padding(padding:const EdgeInsets.only(bottom:Gap.lg),
            child:Text(subtitle,style:theme.textTheme.bodyMedium?.copyWith(color:theme.colorScheme.onSurfaceVariant))),
          ...children,
        ])),
      ]);
    });
    final body=SafeArea(top:false,bottom:false,child:onRefresh==null?scroll:RefreshIndicator(onRefresh:()async{HapticFeedback.lightImpact();await onRefresh!();},edgeOffset:showAppBar&&header==null?60:0,child:scroll));
    if(header==null) return Scaffold(body:body);
    // The header scrolls away; keep a strip of its colour pinned under the
    // transparent status bar so content never runs beneath the clock and icons.
    final top=MediaQuery.paddingOf(context).top;
    return Scaffold(body:AnnotatedRegion<SystemUiOverlayStyle>(value:SystemUiOverlayStyle.light,child:Stack(children:[
      body,
      if(top>0) Positioned(top:0,left:0,right:0,height:top,child:IgnorePointer(child:AnimatedContainer(
        duration:MediaQuery.of(context).disableAnimations?Duration.zero:const Duration(milliseconds:320),
        color:headerColor??theme.colorScheme.surface))),
    ])));
  }
}

/// The one card surface: a flat rounded card on the warm ground, no border.
/// `accent` tints the card and draws a soft border for cards that need you.
class Panel extends StatelessWidget {
  const Panel({super.key,required this.child,this.padding=const EdgeInsets.all(Gap.lg),this.color,this.accent});
  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? color,accent;
  @override
  Widget build(BuildContext context) {
    final c=Theme.of(context).colorScheme;
    final fill=color??(accent==null?c.surfaceContainer:Color.alphaBlend(accent!.withValues(alpha:.09),c.surfaceContainer));
    return Padding(padding:const EdgeInsets.only(bottom:Gap.md-2),child:Material(color:fill,clipBehavior:Clip.antiAlias,
      shape:RoundedRectangleBorder(borderRadius:BorderRadius.circular(16),side:accent==null?BorderSide.none:BorderSide(color:accent!.withValues(alpha:.38))),
      child:Padding(padding:padding,child:child)));
  }
}

/// Section heading with an optional trailing action ("View all").
class SectionLabel extends StatelessWidget {
  const SectionLabel(this.label,{super.key,this.action,this.onAction});
  final String label;
  final String? action;
  final VoidCallback? onAction;
  @override
  Widget build(BuildContext context){
    final t=Theme.of(context).textTheme;
    final c=Theme.of(context).colorScheme;
    return Padding(padding:const EdgeInsets.only(top:Gap.lg,bottom:Gap.xs),child:Row(children:[
      Expanded(child:Text(label,style:t.titleMedium?.copyWith(fontWeight:FontWeight.w800))),
      if(action!=null) TextButton(onPressed:onAction,style:TextButton.styleFrom(padding:const EdgeInsets.symmetric(horizontal:Gap.sm)),
        child:Text(action!,style:t.labelLarge?.copyWith(decoration:TextDecoration.underline,decorationColor:c.outline))),
    ]));
  }
}

/// Compact empty/unknown state: one row with a tinted icon, a title and the
/// honest explanation, plus an optional next step.
class EmptyPanel extends StatelessWidget {
  const EmptyPanel({super.key,required this.icon,required this.title,required this.message,this.action,this.mascot});
  final MascotPose? mascot;
  final IconData icon;
  final String title,message;
  final Widget? action;
  @override
  Widget build(BuildContext context) {
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final body=Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      Row(crossAxisAlignment:CrossAxisAlignment.start,children:[
        if(mascot!=null) SyncMascot(mascot!,size:64) else IconBadge(icon:icon),
        const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
          Text(title,style:t.titleSmall?.copyWith(fontWeight:FontWeight.w700)),
          const SizedBox(height:Gap.xs),
          Text(message,style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant)),
        ])),
      ]),
      if(action!=null)...[const SizedBox(height:Gap.lg),action!],
    ]);
    return Panel(child:MediaQuery.of(context).disableAnimations?body:body.animate().fadeIn(duration:200.ms,curve:Curves.easeOutCubic));
  }
}

/// Small rounded icon on a faint brand tint.
class IconBadge extends StatelessWidget {
  const IconBadge({super.key,required this.icon,this.size=40,this.color});
  final IconData icon;
  final double size;
  final Color? color;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final tint=color??c.primary;
    return Container(width:size,height:size,decoration:BoxDecoration(color:tint.withValues(alpha:.12),borderRadius:BorderRadius.circular(size*.25),border:Border.all(color:tint.withValues(alpha:.22))),
      child:Icon(icon,size:size*.5,color:tint));
  }
}

class PreviewNotice extends StatelessWidget {
  const PreviewNotice({super.key});
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    return Panel(color:c.tertiaryContainer,padding:const EdgeInsets.symmetric(horizontal:Gap.lg,vertical:Gap.md),
      child:Row(children:[Icon(Icons.science_outlined,color:c.onTertiaryContainer),const SizedBox(width:Gap.md),
        Expanded(child:Text('Design preview · sample data only. No remote actions.',style:TextStyle(color:c.onTertiaryContainer)))]));
  }
}

/// Status chip with a leading dot. `active` uses the brand colour; otherwise neutral.
class StatusPill extends StatelessWidget {
  const StatusPill(this.label,{super.key,required this.active,this.color,this.live=false});
  final String label;
  final bool active;
  final Color? color;
  /// Pulses the dot to say "this is a live connection". Use once per screen.
  final bool live;
  @override
  Widget build(BuildContext context) {
    final c=Theme.of(context).colorScheme;
    final tone=color??(active?c.primary:c.onSurfaceVariant);
    return Padding(padding:const EdgeInsets.symmetric(vertical:2),child:Row(mainAxisSize:MainAxisSize.min,children:[
        live?LiveDot(color:tone,size:7):StatusDot(color:tone,size:7),const SizedBox(width:6),
        Text(label,style:TextStyle(fontSize:13,fontWeight:FontWeight.w700,color:tone,height:1.2)),
      ]));
  }
}

class StatusDot extends StatelessWidget {
  const StatusDot({super.key,required this.color,this.size=8});
  final Color color;
  final double size;
  @override
  Widget build(BuildContext context)=>Container(width:size,height:size,decoration:BoxDecoration(color:color,shape:BoxShape.circle));
}

/// Status dot with a soft ring that expands and fades, marking a live link.
/// Static when the system asks to remove animations; pauses when off screen.
class LiveDot extends StatefulWidget {
  const LiveDot({super.key,required this.color,this.size=8});
  final Color color;
  final double size;
  @override
  State<LiveDot> createState()=>_LiveDotState();
}
class _LiveDotState extends State<LiveDot> with SingleTickerProviderStateMixin{
  late final AnimationController pulse=AnimationController(vsync:this,duration:const Duration(milliseconds:1800));
  @override
  void didChangeDependencies(){
    super.didChangeDependencies();
    if(MediaQuery.of(context).disableAnimations){pulse.stop();pulse.value=0;}
    else if(!pulse.isAnimating){pulse.repeat();}
  }
  @override
  void dispose(){pulse.dispose();super.dispose();}
  @override
  Widget build(BuildContext context){
    final s=widget.size;
    return SizedBox(width:s,height:s,child:Stack(clipBehavior:Clip.none,alignment:Alignment.center,children:[
      AnimatedBuilder(animation:pulse,builder:(context,_){
        final t=Curves.easeOutCubic.transform(pulse.value);
        return Transform.scale(scale:1+t*1.6,child:Opacity(opacity:(1-t)*.45,child:StatusDot(color:widget.color,size:s)));
      }),
      StatusDot(color:widget.color,size:s),
    ]));
  }
}

/// Number that rolls to its new value (old slides up and out, new rises in)
/// so a refresh reads as a change, not a flicker. Instant with reduced motion.
class RollingNumber extends StatelessWidget {
  const RollingNumber(this.text,{super.key,this.style});
  final String text;
  final TextStyle? style;
  @override
  Widget build(BuildContext context){
    final still=MediaQuery.of(context).disableAnimations;
    return AnimatedSwitcher(
      duration:still?Duration.zero:const Duration(milliseconds:320),
      reverseDuration:still?Duration.zero:const Duration(milliseconds:180),
      switchInCurve:Curves.easeOutCubic,switchOutCurve:Curves.easeInCubic,
      layoutBuilder:(current,previous)=>Stack(alignment:Alignment.bottomLeft,children:[...previous,if(current!=null)current]),
      transitionBuilder:(child,animation){
        final incoming=child.key==ValueKey(text);
        final offset=Tween<Offset>(begin:Offset(0,incoming ? 0.45 : -0.45),end:Offset.zero).animate(animation);
        return ClipRect(child:SlideTransition(position:offset,child:FadeTransition(opacity:animation,child:child)));
      },
      child:Text(text,key:ValueKey(text),style:style));
  }
}

/// A value-first metric: the number is the hero, the label is secondary.
class MetricTile extends StatelessWidget {
  const MetricTile({super.key,required this.label,required this.value,this.color});
  final String label;
  final int value;
  final Color? color;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    return Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
      RollingNumber('$value',style:mono(t.headlineMedium)?.copyWith(fontWeight:FontWeight.w500,height:1)),
      const SizedBox(height:Gap.sm),
      Row(children:[StatusDot(color:color??c.outline,size:6),const SizedBox(width:6),Flexible(child:Text(label,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant),overflow:TextOverflow.ellipsis))]),
    ]);
  }
}

/// Human name for the agent's reported OS platform.
String platformLabel(String platform)=>const {'win32':'Windows','darwin':'macOS','linux':'Linux'}[platform]??platform;

/// Readable local timestamp with a coarse age, e.g. `2026-11-25 11:13:39 · 2 min ago`.
/// Future timestamps (clock skew between PC and phone) are shown without an age.
String formatTimestamp(DateTime time,{DateTime? now}){
  String two(int v)=>v.toString().padLeft(2,'0');
  final t=time.toLocal();
  final stamp='${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  final age=(now??DateTime.now()).difference(time);
  if(age.isNegative)return stamp;
  final ago=age.inSeconds<60?'just now':age.inMinutes<60?'${age.inMinutes} min ago':age.inHours<48?'${age.inHours} h ago':'${age.inDays} days ago';
  return '$stamp · $ago';
}

/// Short clock time for "last active": `14:05` today, `2026-11-24 14:05` otherwise.
String clockTime(DateTime time,{DateTime? now}){
  String two(int v)=>v.toString().padLeft(2,'0');
  final t=time.toLocal(),n=(now??DateTime.now()).toLocal();
  final hm='${two(t.hour)}:${two(t.minute)}';
  if(t.year==n.year&&t.month==n.month&&t.day==n.day)return hm;
  final y=n.subtract(const Duration(days:1));
  if(t.year==y.year&&t.month==y.month&&t.day==y.day)return 'Yesterday $hm';
  return '${t.year}-${two(t.month)}-${two(t.day)} $hm';
}

/// One-time list entrance: fade and a short rise, staggered for the first few
/// items only (total delay capped at 240 ms). Items that stay mounted do not
/// replay. No movement when the system removes animations.
class EnterStagger extends StatelessWidget {
  const EnterStagger({super.key,required this.index,required this.child});
  final int index;
  final Widget child;
  @override
  Widget build(BuildContext context){
    if(MediaQuery.of(context).disableAnimations)return child;
    final delay=Duration(milliseconds:40*(index<6?index:6));
    return child.animate(delay:delay).fadeIn(duration:220.ms,curve:Curves.easeOutCubic).moveY(begin:12,end:0,duration:260.ms,curve:Curves.easeOutCubic);
  }
}

/// A status pill on its own line, left-aligned.
class StatusPillRow extends StatelessWidget {
  const StatusPillRow({super.key,required this.label,required this.active});
  final String label;
  final bool active;
  @override
  Widget build(BuildContext context)=>Align(alignment:Alignment.centerLeft,child:StatusPill(label,active:active));
}

/// Label on the left, value on the right; hairline between rows.
class FactRow extends StatelessWidget {
  const FactRow({super.key,required this.label,required this.value,this.missing='Unknown',this.monospace=false,this.trailing,this.last=false,this.note});
  final String label;
  final String? value,note;
  final String missing;
  final bool monospace,last;
  final Widget? trailing;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final t=Theme.of(context).textTheme;
    final known=value!=null;
    final base=t.bodyMedium?.copyWith(color:known?c.onSurface:c.onSurfaceVariant);
    return DecoratedBox(
      decoration:BoxDecoration(border:last?null:Border(bottom:BorderSide(color:c.outlineVariant))),
      child:Padding(padding:const EdgeInsets.symmetric(vertical:Gap.md),child:Row(children:[
        SizedBox(width:120,child:Text(label,style:t.bodyMedium?.copyWith(color:c.onSurfaceVariant))),
        const SizedBox(width:Gap.md),
        Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.end,children:[
          Text(known?value!:missing,textAlign:TextAlign.right,style:known&&monospace?mono(base):base),
          if(note!=null) Text(note!,style:t.bodySmall?.copyWith(color:c.onSurfaceVariant)),
        ])),
        if(trailing!=null)...[const SizedBox(width:Gap.md),trailing!],
      ])));
  }
}

/// Small agent label: a coloured glyph tile plus the agent's name. Agents are
/// a tag on a session, never a section of their own.
/// An agent's own logo (assets/agents, the same set as the landing page).
/// Single-colour logos take the text colour, so they read in dark and light.
/// Agents without a logo get a neutral tile with their initial.
class AgentLogo extends StatelessWidget {
  const AgentLogo({super.key,required this.provider,this.size=16,this.label});
  final String? provider;
  final double size;
  final String? label;
  static const _files={'claude-code':'claude-code','claude':'claude-code','codex':'codex','cursor':'cursor','kiro':'kiro','qoder':'qoder','opencode':'opencode',
    'gemini-cli':'gemini-cli','gemini':'gemini-cli','qwen-code':'qwen-code','qwen':'qwen-code','droid':'factory-droid','factory-droid':'factory-droid','grok':'grok',
    'kimi':'kimi','kimi-cli':'kimi','kilo-code':'kilo-code','kilo':'kilo-code','pi':'pi','github-copilot':'github-copilot','copilot':'github-copilot',
    'windsurf':'windsurf','antigravity':'antigravity'};
  static bool has(String? provider)=>_files.containsKey(provider);
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    final file=_files[provider];
    if(file==null){
      final name=label??provider??'';
      return Container(width:size,height:size,alignment:Alignment.center,decoration:BoxDecoration(color:const Color(0xff6A6475),borderRadius:BorderRadius.circular(size/4)),
        child:Text(name.isEmpty?'?':name.characters.first.toUpperCase(),style:TextStyle(fontSize:size*.62,height:1,color:Colors.white,fontWeight:FontWeight.w700)));
    }
    return ExcludeSemantics(child:SvgPicture.asset('assets/agents/$file.svg',width:size,height:size,theme:SvgTheme(currentColor:c.onSurface)));
  }
}

class AgentBadge extends StatelessWidget {
  const AgentBadge({super.key,required this.provider,required this.label});
  final String? provider;
  final String label;
  @override
  Widget build(BuildContext context){
    final c=Theme.of(context).colorScheme;
    return Container(padding:const EdgeInsets.fromLTRB(4,2,7,2),
      decoration:BoxDecoration(color:c.surfaceContainerHigh,borderRadius:BorderRadius.circular(6)),
      child:Row(mainAxisSize:MainAxisSize.min,children:[
        AgentLogo(provider:provider,label:label,size:14),
        const SizedBox(width:5),
        Text(label,style:TextStyle(fontSize:11.5,height:1.2,fontWeight:FontWeight.w700,color:c.onSurface)),
      ]));
  }
}
