// See CloudSaves.h.

#import "CloudSaves.h"

#include "save_sync.h"
#if __has_include("savespace.h")
#include "savespace.h"
#define DM_SAVESPACE 1
#endif

static NSString *const kCloudSaves = @"cloudSavesBookmark";

// Keep the exact URL whose scope was opened. The host writes there after every save, so keep
// access until the launcher changes the folder or the process exits.
static NSURL *opened = nil;

static void close_scope(void) {
    [opened stopAccessingSecurityScopedResource];
    opened = nil;
}

static NSData *fresh_bookmark(NSURL *url) {
    // The picker grants a security scope that lasts while it is held: the bookmark is written with
    // the scope on. One written without it reads back on this run and resolves to nothing from the
    // next launch on.
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *bookmark = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
    if (scoped) [url stopAccessingSecurityScopedResource];
    return bookmark;
}

NSString *dm_cloud_saves_path(BOOL *stale) {
    if (stale) *stale = NO;
    NSData *bookmark = [NSUserDefaults.standardUserDefaults dataForKey:kCloudSaves];
    if (bookmark.length == 0) {
        close_scope();
        return nil;
    }
    BOOL isStale = NO;
    NSError *error = nil;
    NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
    if (!url) {
        close_scope();
        // A re-signed build gets a bookmark the system will not resolve for it. Keep the data, the
        // player may install the same signature again, and let the launcher ask for a new pick.
        fprintf(stderr, "boot: the picked cloud-save folder bookmark does not resolve (%s)\n", error.localizedDescription.UTF8String ?: "no reason given");
        if (stale) *stale = YES;
        return nil;
    }
    if (opened && ![opened.path isEqualToString:url.path]) close_scope();
    if (!opened) {
        if (![url startAccessingSecurityScopedResource]) {
            fprintf(stderr, "boot: could not open access to the picked cloud-save folder (%s)\n", url.path.UTF8String ?: "?");
            if (stale) *stale = YES;
            return nil;
        }
        opened = url;
    }
    if (isStale) {
        // The system still resolves it but asks for a rewrite. Same signature, so a fresh bookmark sticks.
        NSData *again = fresh_bookmark(url);
        if (again) [NSUserDefaults.standardUserDefaults setObject:again forKey:kCloudSaves];
        if (stale) *stale = YES;
    }
    return url.path;
}

BOOL dm_store_cloud_saves(NSURL *url) {
    NSData *bookmark = fresh_bookmark(url);
    NSError *error = nil;
    NSURL *back = nil;
    if (bookmark) back = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:nil error:&error];
    if (!bookmark || !back) {
        // A bookmark that cannot come back is not saved as if it were good.
        fprintf(stderr, "[RED] could not bookmark %s: %s\n", url.path.UTF8String ?: "?",
                error.localizedDescription.UTF8String ?: (bookmark ? "the bookmark does not resolve again" : "no bookmark data"));
        return NO;
    }
    [NSUserDefaults.standardUserDefaults setObject:bookmark forKey:kCloudSaves];
    close_scope();
    fprintf(stderr, "launcher: cloud-save folder set to %s\n", url.path.UTF8String ?: "?");
    return YES;
}

void dm_clear_cloud_saves(void) {
    [NSUserDefaults.standardUserDefaults removeObjectForKey:kCloudSaves];
    close_scope();
}

static NSString *savespace_folder(void);
static void savespace_background(void);

void dm_cloud_saves_env(void) {
    static BOOL fromPick;   // DM_SAVE_SYNC is the one this set, not an env file's
    if (getenv("DM_SAVE_SYNC") && !fromPick) return;
    NSString *own = savespace_folder();
    if (own.length) {
        setenv("DM_SAVE_SYNC", own.fileSystemRepresentation, 1); fromPick = YES;
        fprintf(stderr, "boot: cloud saves through SaveSpace (%s)\n", dm_savespace_account().UTF8String ?: "?");
        savespace_background();
        return;
    }
    BOOL stale = NO;
    NSString *folder = dm_cloud_saves_path(&stale);
    if (stale && !folder) fprintf(stderr, "boot: the cloud-save folder needs to be chosen again; cloud saves are off\n");
    if (folder.length) {
        setenv("DM_SAVE_SYNC", folder.fileSystemRepresentation, 1); fromPick = YES;
        fprintf(stderr, "boot: cloud saves through %s\n", folder.fileSystemRepresentation);
    } else if (fromPick) { unsetenv("DM_SAVE_SYNC"); fromPick = NO; }
}

// ---- SaveSpace ----

#if DM_SAVESPACE
// One client for the app's life; every call but savespace_notify is made under `lock`, as the library asks (savespace.h).
static savespace_client *client;
static NSObject *lock;
static BOOL syncing;   // background syncing runs (savespace_start), between the game's start and a trip to the background

static NSString *support_dir(NSString *name) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    return [support URLByAppendingPathComponent:name].path;
}

// The client, made on first use; NULL when there is no title ID yet
static savespace_client *savespace_client_get(void) {
    if (client) return client;
    const char *title = dm_save_title();
    if (!title || !*title) return NULL;
    NSString *home = support_dir(@"SaveSpace"), *folder = support_dir(@"SaveSpace Folder");
    [NSFileManager.defaultManager createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:nil];
    // Only this game's file: the Mac's folder serves its whole library (save_sync.h), and the server's other games' files are none of this app's
    NSString *pattern = [NSString stringWithFormat:@"%s/save.dmsync", title];
    const char *include[] = { pattern.UTF8String };
    client = savespace_client_new(home.fileSystemRepresentation, "nxnative", folder.fileSystemRepresentation, include, 1);
    if (!client) fprintf(stderr, "[RED] SaveSpace: could not make a client for %s\n", folder.fileSystemRepresentation);
    return client;
}

static void on_event(void *user, const char *game, int status, const savespace_sync_result *r, const char *message);

static savespace_client *savespace_on(void) {
    if (!lock) lock = [NSObject new];
    @synchronized (lock) {
        savespace_client *c = savespace_client_get();
        return c && savespace_is_logged_in(c) ? c : NULL;
    }
}

static NSString *savespace_folder(void) { return savespace_on() ? support_dir(@"SaveSpace Folder") : nil; }

NSString *dm_savespace_account(void) {
    savespace_client *c = savespace_on();
    if (!c) return nil;
    @synchronized (lock) {
        // Each string lasts only until the next of the two calls (savespace.h): copy one before making the other
        NSString *user = [NSString stringWithUTF8String:savespace_username(c)] ?: @"?";
        NSString *server = [NSString stringWithUTF8String:savespace_server(c)] ?: @"?";
        return [NSString stringWithFormat:@"%@ on %@", user, server];
    }
}

NSString *dm_savespace_sync(void) {
    savespace_client *c = savespace_on();
    if (!c) return @"SaveSpace is not set up on this device.";
    @synchronized (lock) {
        // A pass of its own, waited for, even while background syncing runs (the launcher's Play turns that on through dm_cloud_saves_env): the
        // comparison that follows must see the server's file, not whatever a background pass has fetched so far
        BOOL was = syncing;
        if (was) { savespace_stop(c); syncing = NO; }
        savespace_sync_result r = {0};
        int rc = savespace_sync(c, &r);
        if (was && savespace_start(c, on_event, NULL, 3) == SAVESPACE_OK) syncing = YES;
        if (rc != SAVESPACE_OK) {
            fprintf(stderr, "SaveSpace: sync failed (%d): %s\n", rc, savespace_last_error(c));
            switch (rc) {
                case SAVESPACE_ERR_NETWORK: return @"The SaveSpace server could not be reached. Check that this device is on the same network as it.";
                case SAVESPACE_ERR_UNAUTHORIZED: return @"The SaveSpace server no longer accepts this device. Run SaveSpace's setup on the Mac again with this device connected.";
                default: return [NSString stringWithFormat:@"SaveSpace could not sync: %s", savespace_last_error(c)];
            }
        }
        fprintf(stderr, "SaveSpace: in step (%u in, %u out, %u conflicts)\n", r.downloaded, r.uploaded, r.conflicts);
        return nil;
    }
}

static void on_event(void *user, const char *game, int status, const savespace_sync_result *r, const char *message) {
    (void)user; (void)game;
    if (status != SAVESPACE_OK) fprintf(stderr, "SaveSpace: background sync failed: %s\n", message ?: "?");
    else if (r->uploaded || r->downloaded) fprintf(stderr, "SaveSpace: %u sent, %u brought in\n", r->uploaded, r->downloaded);
}

// The host writes the folder's file a few seconds after each save (save_sync.c); a scan every few seconds sends it, as cheap as it is on one small file
static BOOL chosen;   // this session's cloud saves go through SaveSpace (dm_cloud_saves_env)
static void savespace_background(void) {
    savespace_client *c = savespace_on();
    if (!c) return;
    @synchronized (lock) {
        chosen = YES;
        if (syncing) return;
        if (savespace_start(c, on_event, NULL, 3) == SAVESPACE_OK) syncing = YES;
        else fprintf(stderr, "SaveSpace: could not start background syncing: %s\n", savespace_last_error(c));
    }
}

int dm_savespace_flush(void) {
    savespace_client *c = savespace_on();
    if (!c) return 1;
    @synchronized (lock) {
        if (!syncing) return 1;
        savespace_notify(c);
        savespace_stop(c);   // waits for the pass in progress, then runs the one just asked for (savespace.h)
        syncing = NO;
        savespace_sync_result r = {0};
        int rc = savespace_sync(c, &r);   // whether it is in step now
        return rc == SAVESPACE_OK && !r.pending;
    }
}

void dm_savespace_resume(void) {
    if (chosen) savespace_background();
}
#else
static NSString *savespace_folder(void) { return nil; }
static void savespace_background(void) {}
NSString *dm_savespace_account(void) { return nil; }
NSString *dm_savespace_sync(void) { return @"This build has no SaveSpace."; }
int dm_savespace_flush(void) { return 1; }
void dm_savespace_resume(void) {}
#endif
