use anyhow::{Result,ensure};
use pygg_sync_agent::{collector::{self,Collector},contract::{Event,now_ms},discovery,local,relay::{self,Heartbeat},store::Store};
use std::{sync::{Arc,Mutex},time::{Duration,Instant}};
use tokio::sync::{Notify,watch};

#[tokio::main]
async fn main(){
    if run().await.is_err(){eprintln!("Native agent failed. Check local runtime, tokens, port and existing agent instance.");std::process::exit(1);}
}
async fn run()->Result<()>{
    let args:Vec<String>=std::env::args().skip(1).collect();
    ensure!(args.iter().all(|a|matches!(a.as_str(),"--probe"|"--collector"|"--once"|"--doctor"|"--parent-stdin"|"--identity"|"--background"|"--spawn")),"unknown option");
    // --spawn: start a detached background agent and return at once (installer, scripts). The new
    // process has no console and leaves the caller's job when Windows allows it, so it is not
    // ended together with the program that started it.
    if args.iter().any(|a|a=="--spawn"){
        let exe=std::env::current_exe()?;
        let spawn=|flags:u32|{
            let mut cmd=std::process::Command::new(&exe);
            cmd.arg("--background").stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
            #[cfg(windows)]{use std::os::windows::process::CommandExt;cmd.creation_flags(flags);}
            #[cfg(not(windows))]{let _=flags;}
            cmd.spawn()
        };
        // CREATE_NO_WINDOW | DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP, plus CREATE_BREAKAWAY_FROM_JOB if allowed.
        const BASE:u32=0x08000000|0x00000008|0x00000200;
        spawn(BASE|0x01000000).or_else(|_|spawn(BASE))?;
        return Ok(());
    }
    if args.iter().any(|a|a=="--doctor"){
        println!("{}",serde_json::to_string_pretty(&pygg_sync_agent::doctor::run().await)?);return Ok(());
    }
    if args.iter().any(|a|a=="--probe"){
        let (providers,inventory)=discovery::inventory();
        println!("{}",serde_json::to_string_pretty(&serde_json::json!({"platform":local::platform(),"providers":providers,"inventory":inventory,"note":"Installation candidates only"}))?);
        return Ok(());
    }
    if args.iter().any(|a|a=="--identity"){
        let dir=local::directory()?;
        let _lock=local::acquire_lock(&dir)?;
        println!("{}",local::device_id(&dir)?);return Ok(());
    }
    // --background: started by sign-in autostart or the CLI; same as --collector.
    let enabled=args.iter().any(|a|a=="--collector"||a=="--background");
    let once=args.iter().any(|a|a=="--once");
    // Relay is optional: without a saved connection the agent monitors locally and picks up a
    // connection saved later (re-read from the OS vault every 30 s).
    let from_vault=!relay::env_configured();
    let mut target=relay::resolve()?;
    ensure!(!once||target!=relay::Target::Off,"no relay configured");
    let collector_token=if enabled{
        let t=relay::collector_secret()?;
        if let relay::Target::On{token,..}=&target{ensure!(&t!=token,"distinct collector token required");}
        Some(t)
    }else{None};
    let client=relay::client()?;
    let mut target_at=Instant::now();
    let dir=local::directory()?;
    let _lock=local::acquire_lock(&dir)?;
    let device=local::device_id(&dir)?;
    // The data folder was reset but the vault kept the relay login of the old identity: the relay
    // would refuse every heartbeat (device_mismatch) forever. Delete that login on the relay (best
    // effort) and forget it, so the desktop app asks for a new connection code.
    if let Ok(Some(c))=pygg_sync_vault::connection(){
        if c.device_id.as_deref().is_some_and(|d|d!=device){
            if let Ok(mut url)=relay::remote_endpoint(&c.origin){url.set_path("/v1/devices/self");let _=client.delete(url).bearer_auth(&c.token).timeout(Duration::from_secs(5)).send().await;}
            let _=pygg_sync_vault::forget_connection();
            eprintln!("this PC's identity changed since it connected; connect it again with a new code");
        }
    }
    let name=local::device_name();
    let store=Arc::new(Mutex::new(Store::open(&dir.join("native-sessions.sqlite"))?));
    let changed=Arc::new(Notify::new());
    let health=Arc::new(Mutex::new(pygg_sync_agent::health::SyncHealth::default()));
    let quota=Arc::new(Mutex::new(pygg_sync_agent::quota::load_cache(&dir,now_ms())));
    // Project rules are MACed with a vault key; without the vault only session rules exist.
    let approvals=pygg_sync_agent::approvals::Approvals::default().with_rules(pygg_sync_agent::rules::Rules::open(&dir,pygg_sync_agent::trust::vault_secrets().ok().map(|(_,m)|m)));
    // End-to-end signed commands (docs/51 step 3): keys from the OS vault, trusted phones from e2ee.json.
    let e2ee=if enabled{pygg_sync_agent::signed::Runtime::open(&dir,&device,now_ms()).map(Arc::new)}else{None};
    // Remote control runner (sessions started from the phone); inert unless switched on in control.json.
    let projects=if enabled{pygg_sync_agent::projects::Projects::open(&dir.join("projects.sqlite")).ok().map(Arc::new)}else{None};
    let task_queue=if enabled{pygg_sync_agent::queue::Queue::open(&dir.join("task-queue.sqlite"),now_ms()).ok().map(|q|Arc::new(Mutex::new(q)))}else{None};
    let runner=enabled.then(||{
        let r=pygg_sync_agent::control::Runner::new(dir.clone(),device.clone(),pygg_sync_agent::control::find_claude()).with_store(store.clone()).with_quota(quota.clone());
        match &task_queue{Some(q)=>r.with_queue(q.clone()),None=>r}
    });
    let poll_target:Arc<Mutex<relay::Target>>=Arc::new(Mutex::new(target.clone()));
    // Remote desktop sessions (docs/remote-desktop/10): one at a time, opened by a signed desk.open.
    let desk=pygg_sync_agent::desk_session::Manager::default();
    let (shutdown,rx)=watch::channel(false);
    let spool=if std::env::var("PYGG_SYNC_HOOK_SPOOL").as_deref()==Ok("1"){
        collector_token.as_ref().and_then(|secret|pygg_sync_spool::Spool::open(&dir.join("hook-spool.sqlite"),secret,Duration::from_millis(100)).ok())
    }else{None};
    let server=if let Some(secret)=collector_token.clone(){
        let port=std::env::var("PYGG_SYNC_COLLECTOR_PORT").unwrap_or_else(|_|"8788".into()).parse::<u16>()?;
        ensure!(port>0,"invalid port");
        let listener=tokio::net::TcpListener::bind((std::net::Ipv4Addr::LOCALHOST,port)).await?;
        let app=collector::router(Collector{store:store.clone(),device:device.clone(),token:secret,changed:changed.clone(),health:health.clone(),quota:quota.clone(),approvals:approvals.clone(),runner:runner.clone(),projects:projects.clone()});
        let mut stop=rx.clone();
        Some(tokio::spawn(async move{axum::serve(listener,app).with_graceful_shutdown(async move{let _=stop.wait_for(|v|*v).await;}).await}))
    }else{None};
    println!("Pygg Sync agent · relay {} · collector {}",if target==relay::Target::Off{"not connected (local only)"}else{"configured"},if enabled{"enabled"}else{"disabled"});
    // Command long-poll: only while connected and Remote control is on; commands run once each.
    let poller=runner.clone().map(|runner|{
        let target=poll_target.clone();let changed=changed.clone();let client=client.clone();let mut stop=rx.clone();
        let projects=projects.clone();let dir=dir.clone();let store=store.clone();let e2ee=e2ee.clone();let approvals=approvals.clone();let desk=desk.clone();
        tokio::spawn(async move{
            loop{
                let current=target.lock().map(|t|t.clone()).unwrap_or(relay::Target::Off);
                let round=async{
                    let sharing=(projects.is_some()&&pygg_sync_agent::projects::sharing(&dir))||pygg_sync_agent::conversation::sharing(&dir);
                    // With trusted phones, always listen: decisions and Away arrive as signed commands.
                    let required=e2ee.as_ref().is_some_and(|e|e.required());
                    match (&current,runner.config().enabled||sharing||required){
                        (relay::Target::On{url,token},true)=>{
                            // Remote desktop on: keep a TURN credential ready in the background.
                            if e2ee.as_ref().is_some_and(|e|e.desk_enabled()){
                                let (desk,client,url,token)=(desk.clone(),client.clone(),url.clone(),token.clone());
                                tokio::spawn(async move{desk.keep_turn_ready(&client,&url,&token,now_ms()).await;desk.keep_warm(&client,&url,&token,now_ms()).await;});
                            }else{
                                let desk=desk.clone();tokio::spawn(async move{desk.drop_warm().await;});
                            }
                            let raw=pygg_sync_agent::control::poll_raw(&client,&pygg_sync_agent::control::commands_url(url),token).await;
                            if raw.is_empty(){tokio::time::sleep(Duration::from_millis(500)).await;}
                            let mut commands=vec![];
                            for v in raw{
                                if v.get("sig").is_some(){
                                    // Signed by a trusted phone, or ignored (the agent falls back to the PC dialog).
                                    let Some(rt)=e2ee.as_ref()else{continue};
                                    match rt.open_command(&v,now_ms()).map(|o|(o.inner,o.phone_id)){
                                        Ok((pygg_sync_agent::signed::Inner::Command(c),phone))=>commands.push((c,Some(phone))),
                                        Ok((pygg_sync_agent::signed::Inner::Decide{approval_id,behavior,answers,approval_digest,remember},_))=>{approvals.resolve_signed(&approval_id,&behavior,answers,&approval_digest,remember);}
                                        Ok((pygg_sync_agent::signed::Inner::Away{on},_))=>approvals.set_away_signed(on,now_ms()),
                                        Ok((pygg_sync_agent::signed::Inner::DeskOpen{command_id,session_id,perm,offer,viewer},phone))=>{
                                            // Answered on its own task: the helper takes up to a few seconds.
                                            let (Some(rt),Some((x,ed)))=(e2ee.clone(),e2ee.as_ref().and_then(|e|e.phone(&phone)))else{continue};
                                            let (desk,client,url,token,runner)=(desk.clone(),client.clone(),url.clone(),token.clone(),runner.clone());
                                            tokio::spawn(async move{
                                                let req=pygg_sync_agent::desk_session::OpenRequest{command_id:command_id.clone(),session_id,perm,offer,viewer};
                                                let (body,refused)=desk.open(rt.clone(),&client,&url,&token,req,now_ms()).await;
                                                if let Some(e)=refused{runner.refuse(&command_id,e);}
                                                let Some(sealed)=pygg_sync_agent::envelope::seal_reply(rt.device(),&command_id,&x,&ed,rt.keys(),&body)else{return};
                                                let mut u=url.clone();u.set_path("/v1/devices/desk");
                                                let t=std::time::Instant::now();
                                                match client.post(u).bearer_auth(&token).json(&sealed).send().await.and_then(|r|r.error_for_status()){
                                                    Ok(r)=>eprintln!("remote desktop: answer delivered in {} ms ({:?})",t.elapsed().as_millis(),r.version()),
                                                    Err(e)=>eprintln!("remote desktop: answer not delivered: {e}"),
                                                }
                                            });
                                        }
                                        Ok((pygg_sync_agent::signed::Inner::DeskClose{session_id,viewer},_))=>desk.close(&session_id,&viewer),
                                        Err(e)=>{
                                            eprintln!("signed command refused: {e:?}");
                                            // Too old or too far ahead (the phone's clock is off): tell the phone
                                            // instead of leaving the command on "delivered". Only the id is echoed.
                                            if matches!(e,pygg_sync_agent::signed::Rejected::Expired){
                                                if let Some(id)=v.get("commandId").and_then(|x|x.as_str()).filter(|x|uuid::Uuid::parse_str(x).is_ok()){runner.refuse(id,"expired");}
                                            }
                                        }
                                    }
                                }else if !required{
                                    if let Ok(c)=serde_json::from_value::<pygg_sync_agent::control::Command>(v){commands.push((c,None));}
                                }
                            }
                            for (c,phone) in commands{
                                // Replies go only to the phone that asked, sealed and signed (docs/51 step 4).
                                let reply=|body:serde_json::Value|->Option<serde_json::Value>{
                                    if !required{return Some(body);}
                                    let rt=e2ee.as_ref()?;let (x,ed)=rt.phone(phone.as_deref()?)?;
                                    pygg_sync_agent::envelope::seal_reply(rt.device(),&c.command_id,&x,&ed,rt.keys(),&body)
                                };
                                // Diff on request (read-only, project sharing must be on).
                                // Chat on request (read-only, conversation sharing must be on).
                                if c.kind=="transcript"{
                                    let path=c.session_key.as_deref().and_then(|k|store.lock().ok()?.local(k)?.transcript_path);
                                    // Sharing on but no readable transcript (never recorded, moved or deleted): answer
                                    // with an empty chat so the phone does not report "not shared from this PC".
                                    if pygg_sync_agent::conversation::sharing(&dir){
                                        let read=path.zip(dirs::home_dir()).and_then(|(path,home)|pygg_sync_agent::conversation::read(std::path::Path::new(&path),&home).ok());
                                        let (messages,truncated)=read.unwrap_or_default();
                                        if let Some(b)=reply(pygg_sync_agent::conversation::body(&c.command_id,&messages,truncated)){let _=pygg_sync_agent::conversation::upload(&client,url,token,&b).await;}
                                    }
                                    continue;
                                }
                                if c.kind=="diff"{
                                    if let (true,Some(p),Some(id),Some(file))=(pygg_sync_agent::projects::sharing(&dir),&projects,&c.project_id,&c.file){
                                        if let Ok((text,truncated))=p.diff(id,file).await{
                                            if let Some(b)=reply(pygg_sync_agent::projects::diff_body(&c.command_id,file,&text,truncated)){let _=pygg_sync_agent::projects::upload(&client,url,token,&b).await;}
                                        }
                                    }
                                    continue;
                                }
                                runner.execute(c,now_ms());
                            }
                            changed.notify_one();
                        }
                        _=>tokio::time::sleep(Duration::from_secs(5)).await,
                    }
                };
                tokio::select!{_=stop.wait_for(|v|*v)=>break,_=round=>{}}
            }
        })
    });
    let (parent_tx,mut parent_rx)=tokio::sync::oneshot::channel();
    let parent_owned=args.iter().any(|a|a=="--parent-stdin");
    let _unused_parent=if parent_owned{
        std::thread::spawn(move||{use std::io::Read;let mut stdin=std::io::stdin().lock();let mut buf=[0u8;256];loop{match stdin.read(&mut buf){Ok(0)|Err(_)=>break,Ok(_)=>{}}}let _=parent_tx.send(());});None
    }else{Some(parent_tx)};
    let mut signal=Box::pin(async{tokio::select!{_=shutdown_signal()=>{},_=&mut parent_rx,if parent_owned=>{}}});

    let mut inventory_at=Instant::now();
    let (mut providers,mut inventory)=discovery::inventory();
    let mut next_send=Instant::now();
    let mut last_sent:Option<Instant>=None;
    let mut dirty=true;
    // Cursor's approval hooks exist only while Away is on (see installer::set_cursor_approvals).
    let hook_exe=std::env::current_exe().ok().and_then(|e|e.parent().map(|d|d.join(if cfg!(windows){"pygg-sync-hook.exe"}else{"pygg-sync-hook"}))).filter(|p|p.is_file());
    let home=dirs::home_dir();
    let mut cursor_away:Option<bool>=None;
    let apply_cursor=|on:bool|{
        if let (Some(home),Some(hook))=(&home,&hook_exe){let _=pygg_sync_agent::installer::set_cursor_approvals(home,&dir,hook,on);}
    };
    if enabled{apply_cursor(false);cursor_away=Some(false);}
    // Codex usage: read automatically every 5 minutes while Codex was used in the last 30 minutes.
    let mut codex_quota_at:Option<Instant>=None;
    let mut claude_quota_at:Option<Instant>=None;
    let mut ide_quota_at:Option<Instant>=None;
    let mut projects_at:Option<Instant>=None;
    let mut saved_quota:Vec<(String,i64)>=vec![];
    let mut sealer=pygg_sync_agent::envelope::Sealer::default();
    let result=loop{
        if enabled&&codex_quota_at.is_none_or(|t|t.elapsed()>=Duration::from_secs(300)){
            codex_quota_at=Some(Instant::now());
            let recent=store.lock().ok().and_then(|s|s.snapshot(now_ms()).ok()).is_some_and(|rows|rows.iter().any(|r|r.provider=="codex"&&now_ms()-r.last_observed_at<30*60_000));
            if recent{
                if let Some(exe)=pygg_sync_agent::quota::find_codex(){
                    let quota=quota.clone();let changed=changed.clone();
                    tokio::spawn(async move{
                        if let Ok(q)=pygg_sync_agent::quota::probe(&exe).await{
                            if let Ok(mut m)=quota.lock(){m.insert(q.provider.clone(),q);}
                            changed.notify_one();
                        }
                    });
                }
            }
        }
        // Claude usage every 5 minutes with the Claude Code sign-in (works for the desktop app too).
        if enabled&&claude_quota_at.is_none_or(|t|t.elapsed()>=Duration::from_secs(300)){
            claude_quota_at=Some(Instant::now());
            // One small HTTPS read; skipped when there is no current sign-in.
            if let (true,Some(home))=(pygg_sync_agent::installer::share_claude_usage(&dir),home.clone()){
                let quota=quota.clone();let changed=changed.clone();
                tokio::spawn(async move{
                    if let Ok(q)=pygg_sync_agent::claude_usage::probe(&home,now_ms()).await{
                        if let Ok(mut m)=quota.lock(){m.insert(q.provider.clone(),q);}
                        changed.notify_one();
                    }
                });
            }
        }
        // Kiro (cached on this PC) and Cursor (its own usage call), every 5 minutes.
        if enabled&&ide_quota_at.is_none_or(|t|t.elapsed()>=Duration::from_secs(300)){
            ide_quota_at=Some(Instant::now());
            if let Ok(q)=pygg_sync_agent::agent_usage::kiro(now_ms()){
                if let Ok(mut m)=quota.lock(){m.insert(q.provider.clone(),q);}
                changed.notify_one();
            }
            let quota=quota.clone();let changed=changed.clone();
            tokio::spawn(async move{
                if let Ok(q)=pygg_sync_agent::agent_usage::cursor(now_ms()).await{
                    if let Ok(mut m)=quota.lock(){m.insert(q.provider.clone(),q);}
                    changed.notify_one();
                }
            });
        }
        if let Some(r)=&runner{r.tick(now_ms());}
        if let Some(p)=&projects{
            if pygg_sync_agent::projects::sharing(&dir){
                if projects_at.is_none_or(|t|t.elapsed()>=Duration::from_secs(30)){
                    projects_at=Some(Instant::now());
                    let p=p.clone();let changed=changed.clone();
                    tokio::spawn(async move{pygg_sync_agent::projects::refresh(&p,now_ms()).await;changed.notify_one();});
                }
            }else if !p.views().is_empty(){p.set_views(vec![]);}
        }
        if enabled{
            let want=approvals.away();
            if cursor_away!=Some(want){apply_cursor(want);cursor_away=Some(want);}
        }
        if inventory_at.elapsed()>=Duration::from_secs(60){
            (providers,inventory)=discovery::inventory();inventory_at=Instant::now();dirty=true;
        }
        if let Some(spool)=&spool{
            if let Ok(batch)=spool.batch(now_ms(),32){
                for row in batch.entries{
                    let now=now_ms();
                    let event=match Event::parse(row.payload.as_bytes(),now){Ok(e)=>e,Err(_)=>{let _=spool.ack(&row);continue;}};
                    let result=store.lock().map_err(|_|anyhow::anyhow!("store unavailable"))?.ingest(&event,&device,now);
                    match result{Ok(receipt)=>{if receipt.status=="accepted"{dirty=true;}if spool.ack(&row).is_err(){break;}},Err(_)=>break}
                }
            }
        }
        if from_vault&&target_at.elapsed()>=Duration::from_secs(30){
            // Connect / disconnect from the app or CLI takes effect without restarting the agent.
            if let Ok(next)=relay::resolve(){
                let collides=matches!((&next,&collector_token),(relay::Target::On{token,..},Some(c)) if token==c);
                if next!=target&&!collides{target=next;dirty=true;next_send=Instant::now();last_sent=None;approvals.relay_lost();if let Ok(mut t)=poll_target.lock(){*t=target.clone();}}
            }
            target_at=Instant::now();
        }
        if target==relay::Target::Off{approvals.relay_lost();}
        if let relay::Target::On{url,token}=&target{
        // While a prompt waits for the phone, poll every 2 s so the answer arrives quickly.
        let waiting=approvals.has_pending()||runner.as_ref().is_some_and(|r|r.running());
        if Instant::now()>=next_send&&(dirty||waiting||last_sent.is_none_or(|t|t.elapsed()>=Duration::from_secs(20))){
        let mut sessions=store.lock().map_err(|_|anyhow::anyhow!("store unavailable"))?.snapshot(now_ms())?;
        // Conversations: last reply only when sharing is on; whether the phone may continue.
        {
            let share=pygg_sync_agent::conversation::sharing(&dir);
            let config=runner.as_ref().map(|r|r.config());
            let st=store.lock().map_err(|_|anyhow::anyhow!("store unavailable"))?;
            for s in sessions.iter_mut(){
                if !share{s.last_reply=None;}
                s.can_continue=match (&config,st.local(&s.session_key)){
                    (Some(c),Some(local))=>pygg_sync_agent::control::can_continue(c,&local,&s.status),
                    _=>false,
                };
            }
            // A session cut off mid-turn is shown only when the phone can pick it up (send the
            // next prompt); one the phone could only look at stays out of the list.
            sessions.retain(|s|!s.cut_off||s.can_continue);
        }
        let samples:Vec<pygg_sync_agent::quota::Quota>=quota.lock().map_err(|_|anyhow::anyhow!("quota unavailable"))?.values().filter(|q|q.valid(now_ms())).cloned().collect();
        let key:Vec<(String,i64)>=samples.iter().map(|q|(q.provider.clone(),q.observed_at)).collect();
        if key!=saved_quota{pygg_sync_agent::quota::save_cache(&dir,&samples);saved_quota=key;}
        let sample=samples.iter().find(|q|q.provider=="codex").cloned();
        let pending=approvals.pending(now_ms());
        let control=runner.as_ref().map(|r|r.config()).filter(|c|c.enabled);
        let workspaces:Vec<pygg_sync_agent::control::WorkspaceInfo>=control.as_ref().map(|c|c.workspaces.iter().map(|w|pygg_sync_agent::control::WorkspaceInfo{id:w.id.clone(),name:w.name.clone()}).collect()).unwrap_or_default();
        let managed=runner.as_ref().map(|r|r.managed(&approvals.waiting_keys())).unwrap_or_default();
        let results=runner.as_ref().map(|r|r.pending_results()).unwrap_or_default();
        let project_views=projects.as_ref().filter(|_|pygg_sync_agent::projects::sharing(&dir)).map(|p|p.views()).unwrap_or_default();
        let queues=if control.is_some(){runner.as_ref().map(|r|r.queues(now_ms())).unwrap_or_default()}else{vec![]};
        let trusted_phones:Vec<String>=e2ee.as_ref().filter(|e|e.required()).map(|e|e.trusted_ids()).unwrap_or_default();
        let viewers:Option<Vec<String>>=e2ee.as_ref().filter(|e|e.required()).and_then(|e|e.trusted_viewers(&url.origin().ascii_serialization()));
        let payload=Heartbeat{protocol:1,device_id:&device,name:&name,platform:local::platform(),providers:&providers,inventory:&inventory,sessions:&sessions,collector_enabled:enabled,quota:sample.as_ref(),quotas:&samples,approvals:&pending,away:approvals.report(),
            remote_control:runner.as_ref().map(|_|control.is_some()),remote_desktop:e2ee.as_ref().filter(|e|e.required()).map(|e|e.desk_enabled()),workspaces:&workspaces,managed:&managed,command_results:&results,queues:&queues,projects:&project_views,
            signed:e2ee.as_ref().is_some_and(|e|e.required()).then_some(true),trusted_phones:e2ee.as_ref().is_some_and(|e|e.required()).then_some(trusted_phones.as_slice()),viewers:viewers.as_deref()};
        // Signed commands required: the relay gets the skeleton and the sealed, signed box (docs/51 step 4).
        let body=match e2ee.as_ref().filter(|e|e.required()){
            Some(rt)=>sealer.seal(rt,&serde_json::to_value(&payload)?),
            None=>serde_json::to_value(&payload)?,
        };
        let (outcome,reply)=tokio::select!{_=&mut signal=>break Ok(()),r=relay::exchange(&client,url,token,&body)=>r};
        if outcome==pygg_sync_agent::health::Outcome::Accepted{
            // Once signatures are required, the relay's own Away value and decisions are ignored.
            if e2ee.as_ref().is_some_and(|e|e.required()){approvals.relay_reply_signed(reply.away.map(|a|a.on),now_ms());}
            else{approvals.relay_reply(reply.away.map(|a|a.on),now_ms());approvals.resolve(&reply.decisions);}
            if let Some(r)=&runner{r.ack_results(&results);}
        }else{approvals.relay_lost();}
        let retry=health.lock().map_err(|_|anyhow::anyhow!("health unavailable"))?.observe(outcome,now_ms());
        let accepted=outcome==pygg_sync_agent::health::Outcome::Accepted;
        if once{break if accepted{Ok(())}else{Err(anyhow::anyhow!("heartbeat failed"))};}
        if accepted{last_sent=Some(Instant::now());dirty=false;}else{dirty=true;eprintln!("Heartbeat failed; retry scheduled");}
        next_send=Instant::now()+retry.max(Duration::from_secs(2));
        }
        }
        // Local spool continues draining while remote relay is backing off.
        tokio::select!{
            _=&mut signal=>break Ok(()),
            _=changed.notified()=>{dirty=true;tokio::time::sleep(Duration::from_millis(200)).await;},
            _=tokio::time::sleep(Duration::from_secs(2))=>{}
        }
    };
    let _=shutdown.send(true);
    if enabled&&cursor_away==Some(true){apply_cursor(false);}
    if let Some(r)=&runner{r.stop_all();}
    if let Some(task)=poller{let _=tokio::time::timeout(Duration::from_secs(2),task).await;}
    if let Some(task)=server{let _=tokio::time::timeout(Duration::from_secs(4),task).await;}
    result
}
async fn shutdown_signal(){
    #[cfg(unix)]{
        if let Ok(mut term)=tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()){
            tokio::select!{_ = tokio::signal::ctrl_c()=>{},_ = term.recv()=>{}}return;
        }
    }
    let _=tokio::signal::ctrl_c().await;
}
