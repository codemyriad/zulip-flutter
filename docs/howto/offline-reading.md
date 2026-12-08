# Testing offline reading

Start with a test account that has an unread message. Keep the web app open on
another device so you can change the conversation and check what the server
knows while the phone is disconnected.

1. Sign in on the phone while online. Under **Settings → Experimental features**,
   turn on `messageDatabase` (off by default). Set **Mark messages as read on
   scroll** to **Never** so viewing the test topic won’t mark it as read yet.
   Open the topic and a DM and let their messages load. If testing images, open a message with an image and
   wait until it appears.
2. Disconnect the phone from both Wi-Fi and mobile data. Quit and reopen the
   app, without logging out or clearing app data. Reopen the conversations.
   Check that you can read the saved messages and distinguish them from live
   results. The cache is not a full download of the account: reaching the end
   of saved history does not necessarily mean reaching the first message.
3. Mark the topic as read on the phone. Check that the local unread
   count changes but the message is still unread on the web. Quit and reopen
   the phone app again, still offline. From the web, send another message to
   the topic.
4. Reconnect the phone. Check that the new message appears, the saved-data
   notice clears, and the original message becomes read on the web. This
   exercises two different paths: catching up on server events and sending a
   pending local action. It doesn't test sending new messages while offline.

## What the setting controls

`messageDatabase` enables storing indexed message history and tracking which
ranges are available in a conversation. Saved topics and local message search
use that data too. It is not a switch for all persistent storage:

* With the flag off, the app still saves the account's register snapshot and
  subsequent event batches to resume the event queue on startup. Message
  events in that log can contain message bodies.
* Fetched images have a separate per-account disk cache. Pending mark-as-read
  actions also persist independently of the flag. Turning off message history
  is not the same as logging out.
* Logging out removes the account's cached data and pending reads. If testing
  two accounts, log out of just one and check that the other account can still
  reopen its saved conversations.
