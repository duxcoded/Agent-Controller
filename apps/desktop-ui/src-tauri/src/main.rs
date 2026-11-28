#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
mod supervisor;
mod connection;
mod flow;
mod e2ee;
use supervisor::Supervisor;
use pygg_sync_agent::{setup,doctor,installer};
use std::sync::atomic::{AtomicBool,Ordering};
use tauri::{menu::{Menu,MenuItem,PredefinedMenuItem},tray::{MouseButton,MouseButtonState,TrayIconBuilder,TrayIconEvent},image::Image};
use serde::Deserialize;
use serde_json::{json,Value};
use std::sync::Mutex;
use tauri::{Manager,State,AppHandle};
use tauri_plugin_dialog::DialogExt;
use tauri_plugin_clipboard_manager::ClipboardExt;
use tauri_plugin_autostart::ManagerExt;
use tokio::sync::Mutex as AsyncMutex;
type Reply=Result<Value,String>;
pub(crate) struct SetupState{plan:Mutex<Option<Value>>,pub(crate) serial:AsyncMutex<()>}
fn fail()->String{"Operation unavailable. Check trusted local paths and configuration.".into()}
#[tauri::command]
fn catalog()->Reply{Ok(setup::catalog())}
#[tauri::command]
async fn doctor()->Reply{
    match pygg_sync_vault::connection().map_err(|_|"OS credential store unavailable")?{
        Some(c)=>{
            let token=pygg_sync_vault::collector().map_err(|_|"Collector credential unavailable")?;
            Ok(doctor::run_with(Some(c.origin),token,Some(8788)).await)
        },
        None=>Ok(doctor::run().await)
    }
}
#[tauri::command]
fn connection_status()->Reply{connection::status()}
#[tauri::command]
fn connection_save(input:connection::Input)->Reply{connection::save(input)}
#[tauri::command]
fn device_identity()->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    Ok(json!({"deviceId":pygg_sync_agent::local::device_id(&dir).map_err(|_|fail())?}))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PlanOptions{provider:String,host:String,shell:String}
/// Advanced manual setup for providers without automatic install; uses the bundled hook program.
#[tauri::command]
async fn plan(options:PlanOptions,app:AppHandle,state:State<'_,SetupState>)->Reply{
    let _guard=state.serial.lock().await;
    *state.plan.lock().map_err(|_|fail())?=None;
    let hook=flow::hook(&app).ok_or_else(||"Pygg Sync's hook program is missing. Reinstall the app.".to_string())?;
    let p=setup::plan(&options.provider,&options.host,&options.shell,&hook,false).map_err(|e|e.to_string())?;
    *state.plan.lock().map_err(|_|fail())?=Some(p.clone());Ok(p)
}
#[tauri::command]
async fn copy_plan(app:AppHandle,state:State<'_,SetupState>)->Reply{
    let _guard=state.serial.lock().await;
    let plan=state.plan.lock().map_err(|_|fail())?.clone().ok_or_else(fail)?;
    app.clipboard().write_text(serde_json::to_string_pretty(&plan["config"]).map_err(|_|fail())?).map_err(|_|fail())?;
    Ok(json!(true))
}
#[tauri::command]
async fn review(action:String,app:AppHandle,state:State<'_,SetupState>)->Reply{
    let _guard=state.serial.lock().await;
    if !matches!(action.as_str(),"install"|"remove"){return Err(fail());}
    let plan=state.plan.lock().map_err(|_|fail())?.clone().ok_or_else(fail)?;
    let Some(file)=app.dialog().file().set_title("Select existing strict JSON hook configuration").add_filter("JSON",&["json"]).blocking_pick_file()else{return Ok(Value::Null);};
    let path=file.into_path().map_err(|_|fail())?;
    tauri::async_runtime::spawn_blocking(move||setup::review_file(&path,&plan,&action).map_err(|e|e.to_string())).await.map_err(|_|fail())?
}
fn autostart_supported()->bool{cfg!(windows)&&!cfg!(debug_assertions)}
#[tauri::command]
fn startup_set(app:AppHandle,enabled:bool)->Reply{
    if !autostart_supported(){return Err("Startup registration is available only in the installed Windows app.".into());}
    if enabled{
        if supervisor::binary(&app,"pygg-sync-agent").is_none(){return Err("Agent program missing. Reinstall Pygg Sync.".into());}
        app.autolaunch().enable().map_err(|_|"Unable to enable Windows startup")?;
    }else{
        app.autolaunch().disable().map_err(|_|"Unable to disable Windows startup")?;
    }
    Ok(json!({"supported":true,"enabled":enabled}))
}
fn collector_credential()->Result<(u16,String),String>{
    let port=std::env::var("PYGG_SYNC_COLLECTOR_PORT").unwrap_or_else(|_|"8788".into()).parse::<u16>().map_err(|_|fail())?;
    let token=pygg_sync_agent::relay::collector_secret().map_err(|_|"Collector credential unavailable. Click Install first.")?;
    Ok((port,token))
}
#[tauri::command]
async fn codex_usage(app:AppHandle,state:State<'_,SetupState>)->Reply{
    let _guard=state.serial.lock().await;
    let (port,token)=collector_credential()?;
    let Some(file)=app.dialog().file().set_title("Select trusted installed Codex executable").blocking_pick_file()else{return Ok(Value::Null);};
    let path=file.into_path().map_err(|_|fail())?;
    let sample=pygg_sync_agent::quota::probe(&path).await.map_err(|_|"Codex usage unavailable. Sign in locally and use a compatible native Codex version.")?;
    let shared=pygg_sync_agent::quota::publish(port,&token,Some(&sample)).await.is_ok();
    Ok(json!({"sample":sample,"shared":shared}))
}
#[tauri::command]
async fn clear_quota(state:State<'_,SetupState>)->Reply{
    let _guard=state.serial.lock().await;
    let (port,token)=collector_credential()?;
    pygg_sync_agent::quota::publish(port,&token,None).await.map_err(|_|"Could not clear the collector sample. Stop the agent or retry.")?;
    Ok(json!(true))
}
/// "Share Claude usage": wrap Claude Code's status line to read its documented rate limits.
#[tauri::command]
fn usage_share_get()->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    let home=dirs::home_dir().ok_or_else(fail)?;
    Ok(json!({"enabled":pygg_sync_agent::installer::share_claude_usage(&dir),"active":pygg_sync_agent::statusline::installed(&home)}))
}
#[tauri::command]
fn usage_share_set(app:AppHandle,enabled:bool)->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    let home=dirs::home_dir().ok_or_else(fail)?;
    let hook=flow::hook(&app).ok_or("Pygg Sync's hook program is missing. Reinstall the app.")?;
    pygg_sync_agent::installer::set_share_claude_usage(&home,&dir,&hook,enabled).map_err(|e|e.to_string())?;
    usage_share_get()
}
/// "Share project status": git summary + latest test/build per project (FR-08).
#[tauri::command]
fn projects_share_get()->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    Ok(json!({"enabled":pygg_sync_agent::projects::sharing(&dir)}))
}
#[tauri::command]
fn projects_share_set(enabled:bool)->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    pygg_sync_agent::projects::set_sharing(&dir,enabled).map_err(|_|"Could not save the setting.")?;
    projects_share_get()
}
/// Remote control: the phone may run Claude Code here, only in the folders listed in control.json.
fn control_view()->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    let c=pygg_sync_agent::control::load(&dir);
    Ok(json!({"enabled":c.enabled,"continueAny":c.continue_any,"workspaces":c.workspaces,"claudeFound":pygg_sync_agent::control::find_claude().is_some()}))
}
#[tauri::command]
fn control_get()->Reply{control_view()}
/// Let the phone continue any monitored Claude Code session, not only those in the folders below.
#[tauri::command]
fn control_set_continue_any(enabled:bool)->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    pygg_sync_agent::control::set_continue_any(&dir,enabled).map_err(|_|"Could not save the setting.")?;control_view()
}
/// "Share conversations": Claude's last reply on every session, the chat when opened on the phone.
#[tauri::command]
fn conversations_share_get()->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    Ok(json!({"enabled":pygg_sync_agent::conversation::sharing(&dir)}))
}
#[tauri::command]
fn conversations_share_set(enabled:bool)->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    pygg_sync_agent::conversation::set_sharing(&dir,enabled).map_err(|_|"Could not save the setting.")?;
    conversations_share_get()
}
#[tauri::command]
fn control_set_enabled(enabled:bool)->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    pygg_sync_agent::control::set_enabled(&dir,enabled).map_err(|_|"Could not save the Remote control setting.")?;control_view()
}
#[tauri::command]
async fn control_add_workspace(app:AppHandle)->Reply{
    let Some(folder)=app.dialog().file().set_title("Choose a project folder the phone may use").blocking_pick_folder()else{return control_view();};
    let path=folder.into_path().map_err(|_|fail())?;
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    pygg_sync_agent::control::add_workspace(&dir,&path,None).map_err(|e|e.to_string())?;control_view()
}
#[tauri::command]
fn control_remove_workspace(id:String)->Reply{
    let dir=pygg_sync_agent::local::directory().map_err(|_|fail())?;
    pygg_sync_agent::control::remove_workspace(&dir,&id).map_err(|_|fail())?;control_view()
}
/// Remote approvals: is this PC routing permission prompts to the phone ("Away")?
#[tauri::command]
async fn away_status()->Reply{
    let (port,token)=collector_credential()?;
    Ok(pygg_sync_agent::approvals::local_away(port,&token).await.unwrap_or_else(|_|json!({"away":false,"forwarding":false,"unavailable":true})))
}
/// "I'm back": prompts are answered on this PC again. Turning Away on happens on the phone.
#[tauri::command]
async fn away_back()->Reply{
    let (port,token)=collector_credential()?;
    pygg_sync_agent::approvals::local_back(port,&token).await.map_err(|_|"The agent is not running, so prompts are already answered on this PC.")?;
    Ok(json!({"away":false}))
}
#[tauri::command]
fn agent_status(app:AppHandle,supervisor:State<'_,Supervisor>)->Reply{supervisor.status(&app)}
#[tauri::command]
fn agent_start(app:AppHandle,supervisor:State<'_,Supervisor>)->Reply{supervisor.start(&app)}
#[tauri::command]
async fn agent_stop(app:AppHandle)->Reply{
    tauri::async_runtime::spawn_blocking(move||{
        let supervisor=app.state::<Supervisor>();supervisor.stop()?;supervisor.status(&app)
    }).await.map_err(|_|fail())?
}
/// Tray status line and icon. The window reports what it last read; nothing here is guessed.
struct TrayStatus(Mutex<Option<MenuItem<tauri::Wry>>>);
fn tray_icon(state:&str)->Image<'static>{
    match state{
        "running"=>tauri::include_image!("icons/tray-running.png"),
        "waiting"=>tauri::include_image!("icons/tray-waiting.png"),
        "error"=>tauri::include_image!("icons/tray-error.png"),
        _=>tauri::include_image!("icons/tray-stopped.png"),
    }
}
#[tauri::command]
fn tray_state(app:AppHandle,status:State<'_,TrayStatus>,state:String,running:u32,waiting:u32)->Reply{
    let line=match state.as_str(){
        "running"|"waiting"=>{
            let mut parts=vec!["Agent running".to_string()];
            if running>0{parts.push(format!("{running} active"));}
            if waiting>0{parts.push(format!("{waiting} waiting for you"));}
            parts.join(" · ")
        },
        "stopped"=>"Agent stopped".into(),
        "setup"=>"Not set up yet".into(),
        "error"=>"Status unavailable".into(),
        _=>return Err(fail()),
    };
    if let Some(tray)=app.tray_by_id("main"){
        let _=tray.set_icon(Some(tray_icon(&state)));
        let _=tray.set_tooltip(Some(format!("Pygg Sync — {line}")));
    }
    if let Some(item)=status.0.lock().map_err(|_|fail())?.as_ref(){let _=item.set_text(line);}
    Ok(json!(true))
}
fn show_window(app:&AppHandle){if let Some(w)=app.get_webview_window("main"){let _=w.show();let _=w.unminimize();let _=w.set_focus();}}
fn main(){
    // Run by the uninstaller (installer-hooks.nsh) before the files go: take Pygg Sync's hooks and
    // status line out of the agents' settings, so they do not keep calling a missing program.
    if std::env::args().any(|a|a=="--uninstall-hooks"){
        if let (Some(home),Ok(dir))=(dirs::home_dir(),pygg_sync_agent::local::directory()){let _=installer::uninstall(&home,&dir);}
        return;
    }
    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app,_,_|{show_window(app);}))
        .plugin(tauri_plugin_autostart::init(tauri_plugin_autostart::MacosLauncher::LaunchAgent,Some(vec!["--autostart"])))
        .plugin(tauri_plugin_dialog::init()).plugin(tauri_plugin_clipboard_manager::init())
        .manage(Supervisor::default())
        .manage(AtomicBool::new(false))
        .manage(TrayStatus(Mutex::new(None)))
        .setup(|app|{
            let tray_result=(|| -> tauri::Result<()> {
                // Read-only status line (disabled: it is information, not a control).
                let status=MenuItem::with_id(app,"status","Checking status…",false,None::<&str>)?;
                let open=MenuItem::with_id(app,"open","Open Pygg Sync",true,None::<&str>)?;
                let quit=MenuItem::with_id(app,"quit","Quit Pygg Sync",true,None::<&str>)?;
                let menu=Menu::with_items(app,&[&status,&PredefinedMenuItem::separator(app)?,&open,&quit])?;
                if let Ok(mut slot)=app.state::<TrayStatus>().0.lock(){*slot=Some(status);}
                TrayIconBuilder::with_id("main").menu(&menu).show_menu_on_left_click(false).tooltip("Pygg Sync").icon(tray_icon("stopped"))
                .on_tray_icon_event(|tray,event|{
                    if let TrayIconEvent::Click{button:MouseButton::Left,button_state:MouseButtonState::Up,..}=event{show_window(tray.app_handle());}
                })
                .on_menu_event(|app,event|match event.id.as_ref(){
                    "open"=>show_window(app),
                    "quit"=>{let handle=app.clone();tauri::async_runtime::spawn_blocking(move||{if handle.state::<Supervisor>().stop().is_ok(){handle.exit(0);}else{show_window(&handle);}});},
                    _=>{}
                }).build(app)?;
                Ok(())
            })();
            app.state::<AtomicBool>().store(tray_result.is_ok(),Ordering::Relaxed);
            let monitoring=dirs::home_dir().is_some_and(|h|installer::status(&h,flow::hook(app.handle()).as_deref())["monitoring"]==true);
            let sign_in=autostart_supported()&&std::env::args().any(|a|a=="--autostart")&&app.autolaunch().is_enabled().unwrap_or(false);
            // Once monitoring is set up, opening the app (at sign-in, by hand or right after an
            // update) runs the agent in the background unless one already runs (CLI or sign-in).
            supervisor::restore_runtime(app.handle());
            if monitoring{
                let running=app.state::<Supervisor>().status(app.handle()).ok().is_some_and(|s|s["running"]==true);
                if !running{let _=app.state::<Supervisor>().start(app.handle());}
            }
            // Restart the agent if it stops on its own (crash, killed); see Supervisor::keep_alive.
            let handle=app.handle().clone();
            std::thread::spawn(move||loop{std::thread::sleep(std::time::Duration::from_secs(10));handle.state::<Supervisor>().keep_alive(&handle);});
            // Sign-in start: the window stays hidden in the tray.
            if sign_in&&monitoring&&tray_result.is_ok(){
                if let Some(window)=app.get_webview_window("main"){let _=window.hide();}
            }
            Ok(())
        })
        .on_window_event(|window,event|{
            if let tauri::WindowEvent::CloseRequested{api,..}=event{
                if window.state::<AtomicBool>().load(Ordering::Relaxed){api.prevent_close();let _=window.hide();}
            }
        })
        .manage(SetupState{plan:Mutex::new(None),serial:AsyncMutex::new(())})
        .manage(e2ee::E2ee::default())
        .invoke_handler(tauri::generate_handler![e2ee::e2ee_status,e2ee::e2ee_offer,e2ee::e2ee_poll,e2ee::e2ee_confirm,e2ee::e2ee_forget,e2ee::e2ee_reset,e2ee::rules_list,e2ee::rules_remove,flow::setup_status,flow::setup_install,flow::setup_uninstall,flow::connect_code,flow::disconnect,catalog,doctor,plan,copy_plan,review,agent_status,agent_start,agent_stop,connection_status,connection_save,device_identity,startup_set,codex_usage,clear_quota,tray_state,away_status,away_back,control_get,control_set_enabled,control_add_workspace,control_remove_workspace,usage_share_get,usage_share_set,projects_share_get,projects_share_set,control_set_continue_any,conversations_share_get,conversations_share_set])
        .run(tauri::generate_context!()).expect("Pygg Sync desktop setup failed");
}
