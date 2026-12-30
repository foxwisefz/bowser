# Saved

Like a post on your phone and find it later on your Mac. Saved reads recent
likes and bookmarks from the same X account you use in Bowser. You can use
it with History turned off.

## Connect X

1. Sign in to X in a regular Bowser profile.
2. Choose **Go → Saved** or press **⌘K**, type **Saved** and press Return.
3. Click **Find my X account**. Bowser checks the profile link on your X
   bookmarks page. Confirm the handle before continuing.
4. Choose Likes, Bookmarks, or both. Choose whether to check automatically,
   then click **Import from X**.

To try it, bookmark a post on your phone using that account. Wait until it
appears in Bookmarks on X, then click **Sync now** in Saved on your Mac.
A post you already have gets both labels if you like and bookmark it.

## Find a post

Press **⌘K** and type `saved: pocket computers`. Return opens a match in
your profile. **⌘Return** opens the full results. In the Saved window, use
**⌘F** to focus search and **⌘R** to check again. Filter by collection or
search for an author’s handle.

Keyword search works immediately. **Enable semantic search** downloads
the same optional 388 MB model used by History. It runs locally. Try
searching for “baking bread” to find a post about sourdough. Search covers
authors, post text, quoted posts, visible link cards and available image descriptions.
Saved does not download original videos or transcribe audio.

## What gets saved

* Each check reads up to 80 recent posts per selected collection, with a
  maximum of 12 scroll steps. This is a rolling collection, so older posts
  and posts removed before a check can be missed. Dates show when Bowser
  first imported the post.
* With automatic checks enabled, Bowser checks about every 15 minutes
  while running, including in the background. In Low Power Mode it checks
  hourly. The Mac must be awake and online. You can always sync manually.
* A sign-out or different X account pauses automatic checks. Sign back in
  as the connected account and choose **Sync now**. If a collection
  cannot be read, previous copies remain available.
* Saved keeps a separate local database per Bowser profile and connected
  account under `~/.bowser/saved`. It does not upload your archive to a
  Bowser service. Checks use a short-lived WebKit process and the X
  cookies for that profile. X receives requests for your account pages.
* Clearing History, unliking and unbookmarking leave the local copy intact.
  Choose **Forget post** in the post menu to remove it and skip it on
  future checks. Bowser keeps a hash of its URL to recognize it.
* Use the menu beside **Sync now** to change which collections are checked,
  pause automatic checks or **Disconnect and erase**. Turning off a collection
  keeps the posts already imported. Erasing removes this account’s library and forgotten-post hashes
  from Bowser. It leaves X unchanged. Each profile can connect one X account
  at a time.
