//! Whether the PC's focused element takes text (docs/remote-desktop/14), so the phone can show its
//! keyboard when a tap lands in an input box and put it away when it does not, like Chrome Remote
//! Desktop. After a click (or Tab) the helper asks UI Automation once, on its own thread, and the
//! session sends message 132 on `ctl`: 132, 1 = text field focused, 0 = not.
//!
//! Chrome draws no Win32 caret, so GetGUIThreadInfo cannot tell; UI Automation can (measured on
//! this PC: an <input> or <textarea> is an Edit whose value is not read-only, a contenteditable is a
//! Group with the text pattern, the page itself is a Document whose value is read-only).
use std::sync::{mpsc, Mutex, OnceLock};
use std::time::Duration;

/// (text field focused, how many checks finished). The session sends each new result.
pub static TEXT_FOCUS: Mutex<(bool, u64)> = Mutex::new((false, 0));
static REQUESTS: OnceLock<Mutex<mpsc::Sender<()>>> = OnceLock::new();

/// Asks for a check a moment from now (the app moves focus when the button goes up). Never blocks.
pub fn check_soon() {
    let tx = REQUESTS.get_or_init(|| {
        let (tx, rx) = mpsc::channel();
        let _ = std::thread::Builder::new().name("focus".into()).spawn(move || worker(rx));
        Mutex::new(tx)
    });
    if let Ok(tx) = tx.lock() { let _ = tx.send(()); }
}

#[cfg(windows)]
fn worker(rx: mpsc::Receiver<()>) {
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED};
    use windows::Win32::UI::Accessibility::{CUIAutomation, IUIAutomation};
    // SAFETY: COM for this thread only; the automation object lives on it.
    let uia: Option<IUIAutomation> = unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER).ok()
    };
    let Some(uia) = uia else { println!("focus: UI Automation unavailable"); return };
    while rx.recv().is_ok() {
        std::thread::sleep(Duration::from_millis(150));
        while rx.try_recv().is_ok() {} // one check covers every click so far
        let text = editable(&uia);
        let mut g = TEXT_FOCUS.lock().unwrap();
        g.0 = text;
        g.1 += 1;
    }
}

#[cfg(windows)]
fn editable(uia: &windows::Win32::UI::Accessibility::IUIAutomation) -> bool {
    use windows::Win32::UI::Accessibility::*;
    // SAFETY: plain COM calls on objects this thread owns; failures mean "not a text field".
    unsafe {
        let Ok(e) = uia.GetFocusedElement() else { return false };
        // A value that can be written: input boxes, search fields, combo boxes you can type in.
        if let Ok(v) = e.GetCurrentPatternAs::<IUIAutomationValuePattern>(UIA_ValuePatternId) {
            return v.CurrentIsReadOnly().map(|r| !r.as_bool()).unwrap_or(false);
        }
        if e.CurrentControlType().is_ok_and(|t| t == UIA_EditControlTypeId) { return true; }
        // Rich text without a value (contenteditable, Word, the new Notepad).
        e.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId).is_ok()
    }
}

#[cfg(not(windows))]
fn worker(_rx: mpsc::Receiver<()>) {}
