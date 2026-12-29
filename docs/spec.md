# First version

The Windows app shows the phone's photos and files over home Wi-Fi and lets you
organize them there, with no cable or cloud.

| Area | In the first version | Later |
| --- | --- | --- |
| View | Folders, a photo and video grid by date or by album with a filter for photos or videos, newest or oldest first, and a jump to a date, thumbnails, image preview, videos that play on the PC without being copied, search by name, type, size and date | |
| Copy | Phone to PC and PC to phone, several files at once, and automatic photo backup | |
| Organize | New folder, move, rename, delete to a restorable trash folder | Bulk rename |
| Storage | Which folders, files and file types fill the phone, as a list and a map, files worth cleaning up, and duplicates | Size of each app, similar photos |
| Devices | One phone, one PC, same network | Several devices, access away from home |

In Files, a folder shows as a list or as thumbnails. Only the previews on screen
are loaded. An open photo or video can be copied to the PC, moved, renamed and
deleted, with the same questions as in the lists. After a move or delete the next
one opens, and after the last one the viewer closes.

An open photo or video zooms up to six times with the mouse wheel, a pinch on a
touchpad, the buttons in the corner or the + and - keys, and a drag moves around
in it. 0 shows all of it again, as does every newly opened file. A double click
zooms a photo in and out. A zoomed photo is loaded again, sharper, at up to 4096
pixels on its long edge. A video keeps playing while zoomed, and a click still
plays and pauses it.

The information button, or the I key, shows the open file's details beside it:
name, folder, size and date of last change, and what the file says about itself,
such as its pixel dimensions, length, date taken, camera, exposure and place.
The phone reads these from the file only when they are asked for.

## Build order

1. **Read-only browsing.** Pair, browse folders and photos, copy to the PC. Done
   when a phone photo opens on the PC.
2. **Organizing.** Copy to the phone, new folder, move, rename, delete, restore,
   drag and drop.
3. **Real-device testing.** Large folders, dropped Wi-Fi, locked phone, then an
   APK and a Windows installer.

Automatic photo backup and search came after these, as separate work (see Photo
backup and Search). Drag and drop between the
phone and Windows folders is part of step 2.

## Roles

The phone runs an HTTPS server on port 45655. The PC is the client. The PC finds
the phone with a UDP question (port 45654, multicast and broadcast) or by a typed
address. Answers to that question are not trusted.

## Pairing and safety

1. The phone accepts one pairing request, and only for two minutes after someone
   taps "Pair a computer". A request that is abandoned ends the two minutes.
2. Both screens show a six-digit code computed from the phone's certificate and
   random numbers from both sides. The PC commits to its number before it sees the
   phone's, so an impostor cannot search for a matching code. Both sides confirm.
3. The PC remembers the phone's certificate and refuses any other. The phone gives
   the PC a random 256-bit key and keeps only its hash. Every request carries it.
4. Removing a PC on the phone ends its access at once, including running copies.
5. Only paths inside the shared storage are served, after links are resolved.
6. Copies never overwrite a file without asking. Interrupted copies continue, and
   an incomplete file never has the final name. The PC moves file contents in an
   isolate of its own, with a connection that checks the same certificate. It
   copies two files at a time from the phone, but asks one question at a time.
7. Deleting on the phone moves items to `.localfiles-trash` in the same storage,
   with a note of where they came from. The PC asks first, and a file that changed
   since the PC showed it is kept. Restoring never replaces anything. Only items
   in the trash can be deleted for good, and the PC asks again, saying how much
   will be gone.
8. A move, rename or copy that meets a taken name changes nothing until the person
   chooses. "Replace" sends the old item to the trash.
9. The phone refuses to change its storage roots, the `Android` folder and the
   folders directly in it.
10. Changes are sent once and never repeated after a lost connection, except file
    copies, which continue where they stopped.
11. Sharing runs only while switched on, with a visible notification.

## Drag and drop

- Files and folders dropped from Windows on the Files screen are copied into the
  phone folder that is open, with the same questions as any other copy. The list
  of storages does not accept a drop.
- Files dragged from Photos or Files to a Windows folder are copied there. If the
  dragged file is selected, all selected files go along. Windows writes these
  files, so it asks its own questions about taken names.
- Folders cannot be dragged out, because Windows wants every file listed before
  the drag starts. "Copy to this computer" does copy folders.
- A file that changed on the phone since it was listed is refused, not mixed.

## Storage map

1. The phone adds up folder sizes itself, in the background, when the PC asks.
   A scan only reads, does not follow links, and can be cancelled.
2. The PC shows folders with their share of the parent folder, the 1,000 largest
   files in total and per type, and the totals per type. Hidden folders count.
3. Sizes are from the last scan, and the PC shows when that was. The phone keeps
   them until sharing stops.
4. What the scan cannot see is shown as "Apps and system". That is the used space
   minus the files that were counted. The app's own trash is shown apart, because
   it takes space until it is emptied. Folders that Android keeps closed are
   marked, never shown as empty. Folders newer than the scan have no size yet,
   and say so.

## Cleaning up

1. The last scan also groups files that are worth a look: large files, old
   screenshots and screen recordings, old files in the Download folder, app
   installers, and WhatsApp media. Large means 100 MB and old means 30 days,
   and the person can change both. The other groups can be narrowed to old files
   too, and all but the installers to one type of file. A file can be in several
   groups, so the groups are never added up.
2. Nothing is selected in advance, and there is no button that cleans
   everything. The person selects files and deletes them as in any other list,
   so they go to the trash and can be restored.
3. The PC says that the trash takes space until it is emptied, how much that
   is, and leads there.
4. WhatsApp's chats and backups are never suggested, not even as large files or when a backup was copied elsewhere.
   Neither are hidden files and files in hidden folders, which belong to apps.
   The PC warns that deleted WhatsApp media may no longer open in the chats.
5. A list holds the 1,000 largest files and says so when there are more. Files
   that were changed or removed since the scan are left out.
6. Every group, duplicates included, can be sorted by size, date or name, and
   shown as a list or as thumbnails. The largest come first, and screenshots
   show as thumbnails, until the person chooses otherwise. Neither choice
   changes what is selected.
7. A photo or video opens large from the list. There it can be deleted, also with
   the Delete key, and the next one opens. It says how many there are and how
   large this one is.
8. A file is marked as backed up only if the photo backup copied this version of
   it from this path on this phone, and the backup folder has a file with its
   name, size and date at that moment. This is checked when the list loads, when
   a backup ends and when the person returns to the window, also for a file that is
   open. During the check nothing is marked. The content is not
   compared, and other copies on the PC are not marked.

## Photo backup

1. The person chooses a folder on the PC, and either all photos and videos or
   only new ones. New is everything that was not on the phone at that moment,
   whatever its date. It can be turned off at any time.
   The person also chooses the phone folders: all, also ones that are new later,
   or only some. Changing this removes nothing from the backup. A folder that is
   chosen later brings its photos too, with "only new" those that came after the
   backup was set up. When a full look finds nothing in a chosen folder, the
   page names it, because it may have been renamed or moved.
2. The PC does the work: it looks for new photos every two minutes. That needs
   the PC app running, sharing on, and the same network (see Running in the
   background). The Backup page says so, and says what it is waiting for.
   Usually it looks at the newest photos of the chosen folders only,
   and at all of them when it starts, every six hours, and after a problem.
3. It only copies. It never changes the phone, and never replaces or deletes a
   finished file on the PC. A taken name gets a number.
4. Each phone folder gets a folder with its name. The PC remembers the path, size
   and date of what it copied. So a photo is not copied twice, not even after it
   was moved on the phone or its copy was removed from the PC. If this memory is
   lost, files with the same name, size and date count as copied.
5. An edited photo is copied again, beside the first version.
6. A backup that was interrupted continues, also in the middle of a file. It lets
   copies that the person starts go first, between two files.
7. If the backup folder is missing or its disk is full, the backup stops and says
   so. It does not create the folder again, because its drive may be unplugged.
   A single file that fails does not stop the others, and is tried again within
   half an hour. Unfinished files of the backup are removed once they are of no
   more use.
8. After another phone is paired, or the same one again, the backup waits until
   the person continues it.

## Running in the background

The Backup page on Windows has two switches, both off at first.

1. **Start with Windows** opens the app when the person signs in, minimized, or
   hidden if the other switch is on too. The entry is rewritten each time the
   app opens, so it follows the folder of the version used last.
2. **Keep running near the clock** makes closing the window hide it. The icon
   opens it again, and its menu quits. A video that was playing pauses.
   A question about a taken name brings the window back.
3. The app runs only once. Opening it again shows the running window. Opening it
   from another folder, as after an update, asks before it closes the running
   one. Versions before this one are not noticed.

## Search

1. The phone does the looking and sends only what matches. It reads the folders
   as they are at that moment, so no storage scan is needed first.
2. Words typed for the name can be in any order and any case. A type, a size and
   a date of last change narrow the result, also without any words.
3. Folders are found by their name only, so not once a type, size or date is
   chosen. Hidden files, the app's trash and folders that Android keeps closed
   are not searched. A newer search stops the one before it.
4. The PC gets the first 1,000 matches in the chosen order and says how many
   there are in all.
5. Results can be opened, copied, moved, renamed, deleted and dragged out as in
   the other lists, or shown in their folder in Files.
   A folder and something inside it cannot both be selected, and two folders
   with one name are copied into separate folders.

## Duplicates

1. The PC asks for the search, because the phone has to read files completely.
   Each search starts with a new scan, so that new files are included.
   Only files of 100 kB and more that share their size are compared, by the
   SHA-256 of their whole content. Files that are never suggested for cleaning up
   are left out here too.
2. In each group all but one are selected in advance. The one that stays is
   from the camera folder if there is one, then the oldest. Files in Download
   and WhatsApp stay only if there is no other. The person can choose another.
3. One of each always stays. The PC does not let the last one be selected, and
   the phone refuses to delete a file unless another file of its group is still
   there, unchanged since the search. It checks this right before each file, when
   no other change can come in between.

## Copy, then delete

1. A file goes to the phone's trash only after the SHA-256 of its copy on the PC
   matches the one the phone computes. The copy is checked before it gets its
   final name. If it differs, it is discarded and the file stays on the phone.
2. A file that changed after the check stays, and so do skipped files.
3. Nothing is deleted when the copy is cancelled or the connection is lost.
   Doing it again recognizes files that are already on the PC. Cancelling also
   ends a check that is running, on both sides.
4. It works on files, not folders, because a folder may get new files while it is
   copied.
5. Nothing else can be deleted or moved from the PC until the originals are in
   the trash.

## Playing videos

1. A video plays straight from the phone. Nothing is saved on the PC, and jumping
   ahead fetches only from that point on.
2. The video player cannot check the phone's certificate, so it reads from a relay
   inside the PC app. The relay listens on this computer only, answers only at an
   address holding a random secret, serves only the open video, and stops when
   the video is closed. It asks the phone as every other request does.
   It refuses files that do not begin like a video, because the player would
   contact the addresses in a playlist, whatever its name is.
3. The relay runs in an isolate of its own, so that a large video does not keep
   the window from responding.

## Choosing a folder or files on the PC

On Windows the dialog runs on a thread of its own. Windows loads Explorer before
it shows the dialog, and the app must keep responding meanwhile. Quitting the app
cancels an open dialog first.

## Android limits

- Files of cloned apps, such as a second WhatsApp, are in a separate storage. It
  is shared as "Cloned apps" when Android allows reading it.
- "All files access" is needed. Other apps' folders in `Android/data` stay closed.
- The app targets Android 16. Targeting Android 17 requires asking for the local
  network permission.
- Phone makers may stop background apps. The app asks to be exempt from battery
  optimization.
