// Cloud saves on the iPhone (dm/host/save_sync.h): the iCloud Drive folder the player picked in the
// launcher's Cloud saves section (Launcher.swift), remembered across launches. The Mac app chooses the
// same folder in its settings window. The host brings the save in from there when the game starts and
// sends it there after each save.
//
// iOS does not let an app remember a path outside its sandbox. It lets it keep a bookmark: the document
// picker grants access to the folder, and the bookmark resolves to it again after a relaunch. The
// bookmark is bound to the app's signing identity, so a re-signed build cannot resolve it, and the
// launcher asks the player to pick the folder again.

#import <Foundation/Foundation.h>

/// The picked folder, or nil when there is none or access could not be opened. `stale` (optional)
/// is set when a bookmark needs a refresh or the folder could not be opened.
NSString *dm_cloud_saves_path(BOOL *stale);

/// Store a bookmark for the folder the player just picked. Returns NO when the system refuses to make one.
BOOL dm_store_cloud_saves(NSURL *url);

/// Forget it: cloud saves off.
void dm_clear_cloud_saves(void);

/// Puts the picked folder into DM_SAVE_SYNC before the game starts (front_ios.m, at Play), its
/// security scope held for the session. A DM_SAVE_SYNC from an env file or the launch environment
/// wins. Turning cloud saves off in the launcher clears the one this set. With SaveSpace on (below)
/// it is SaveSpace's folder instead, and SaveSpace syncs it in the background from then on.
void dm_cloud_saves_env(void);

// SaveSpace, a save server the player runs on their own Mac, in place of iCloud Drive. Built in when build_ipa.sh ran with SAVESPACE_ROOT; on when this device is
// logged in to it (SaveSpace's config in Library/Application Support/SaveSpace: its setup script on
// the Mac copies a device login there). The cloud-saves folder is then one in the app's container
// that SaveSpace keeps in step with the server, holding <title ID>/save.dmsync as an iCloud folder
// would; the host's save sync (dm/host/save_sync.h) compares and replaces saves as it always does.

/// "<account> on <server>" while SaveSpace is on, else nil.
NSString *dm_savespace_account(void);

/// Brings the server's save file in and sends this device's out, now. Blocks: call it off the main
/// thread. nil when the folder is in step with the server, else why not (for the player).
NSString *dm_savespace_sync(void);

/// The app is going to the background: sends a save the host just wrote to the folder (call after
/// save_sync_flush) and waits for it, then pauses background syncing. 1 = in step, 0 = not.
int dm_savespace_flush(void);

/// Back in the foreground: background syncing resumes.
void dm_savespace_resume(void);
