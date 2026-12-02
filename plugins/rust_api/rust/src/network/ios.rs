use block2::RcBlock;
use std::ffi::{c_char, c_int, c_void};
use std::ptr::null_mut;
use std::sync::Mutex;

use super::Notifier;
use crate::api::network::NetworkState;

const NW_PATH_STATUS_SATISFIED: c_int = 1;
const NW_INTERFACE_TYPE_WIFI: c_int = 1;

#[link(name = "Network", kind = "framework")]
unsafe extern "C" {
    fn nw_path_monitor_create() -> *mut c_void;
    fn nw_path_monitor_set_queue(monitor: *mut c_void, queue: *mut c_void);
    fn nw_path_monitor_set_update_handler(
        monitor: *mut c_void,
        handler: &block2::Block<dyn Fn(*mut c_void)>,
    );
    fn nw_path_monitor_start(monitor: *mut c_void);
    fn nw_path_get_status(path: *mut c_void) -> c_int;
    fn nw_path_uses_interface_type(path: *mut c_void, kind: c_int) -> bool;
}

unsafe extern "C" {
    fn dispatch_queue_create(label: *const c_char, attr: *mut c_void) -> *mut c_void;
}

static WIFI: Mutex<Option<bool>> = Mutex::new(None);

pub fn state() -> Option<NetworkState> {
    let wifi = (*WIFI.lock().ok()?)?;
    Some(NetworkState { wifi, vpn: false })
}

/// Network.framework reports path changes on iOS, including transitions
/// between Wi-Fi and cellular. The VPN bit is intentionally false here:
/// Network.framework does not expose a reliable active-VPN flag, and the
/// Runner observes its own Packet Tunnel status through NetworkExtension.
pub fn watch(notifier: Notifier) {
    // SAFETY: the queue, monitor, and update block are process-lifetime
    // objects. Network.framework retains the block after it is installed.
    unsafe {
        let queue = dispatch_queue_create(c"flclash.network-watch".as_ptr(), null_mut());
        if queue.is_null() {
            return;
        }
        let monitor = nw_path_monitor_create();
        if monitor.is_null() {
            return;
        }
        let paths = notifier.clone();
        let handler = RcBlock::new(move |path: *mut c_void| {
            let wifi = nw_path_get_status(path) == NW_PATH_STATUS_SATISFIED
                && nw_path_uses_interface_type(path, NW_INTERFACE_TYPE_WIFI);
            if let Ok(mut current) = WIFI.lock() {
                *current = Some(wifi);
            }
            paths.changed();
        });
        nw_path_monitor_set_queue(monitor, queue);
        nw_path_monitor_set_update_handler(monitor, &handler);
        nw_path_monitor_start(monitor);
        std::mem::forget(handler);
    }
}
