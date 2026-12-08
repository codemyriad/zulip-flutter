# Testing offline reading

Use an account with an unread channel message. Sign in to the same account
on the web to check read state while the phone is offline. Leave the test
conversation closed on the web so the browser won’t mark it as read.

1. With the phone online, enable `messageDatabase` under **Settings →
   Experimental features**. Set **Mark messages as read on scroll** to
   **Never**. Open the unread topic and a DM. Wait for their messages and
   any images you want to test to load.
2. Turn off Wi-Fi and mobile data. Quit and reopen the app without logging
   out. Open both conversations. Check that the saved messages are readable,
   the app identifies them as saved, and any images you loaded appear.
   Older history may be missing.
3. Mark the topic as read on the phone. Its unread count should drop on the
   phone but not on the web. Restart the phone app offline and check that
   the topic stays read. Send a new message to the topic from another account.
4. Reconnect the phone. Check that the new message appears, the saved-message
   notice clears, and the original message is now read on the web.

## What the setting controls

`messageDatabase` is off by default. It saves message history for offline
reading, topic lists, and search. Even with it off, the app keeps:

* The account snapshot and event log used to resume the event queue.
  Message events can include message bodies.
* Cached images and pending mark-as-read requests.

Logging out clears these for that account. To test with two accounts, log
out of one and check that the other can still open its saved conversations.
