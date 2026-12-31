# Changelog

## 0.1.7

- Errors of the SDK and of its server are reported to TruSend: what failed, the SDK and OS version and the
  device model, with nothing about the visitor. The reports follow storage consent and are turned off in the
  TruSend Portal. The App Store privacy answers stay the same

## 0.1.6

- A visitor who closed the chat in a conversation less than 30 minutes ago returns to it; after a
  restart of the app, only with storage consent
- A link whose text is an email address, such as `help@acme.com`, shows the real site when it leads
  elsewhere
- React Native and Flutter: a notification tapped while the app was not running opens the
  conversation once the SDK is also configured in native code, see the updated pages
- The documentation covers what the chat opens, attachments, proactive messages and how to report a
  vulnerability

## 0.1.5

- A web address without a host, such as `https:///example.com`, is no longer a link: a browser opens
  it as a site, but the check of the link text could not see where it leads
- Empty lines in the name of a product no longer push the real address out of its tile; a long
  source title is cut in the middle, so that the address stays visible

## 0.1.4

- A long message made of addresses joined together no longer freezes the screen
- A link whose text names a site in a zone such as `.shop`, `.app` or `.bank` without `https://`
  shows the real site when it leads elsewhere; a text that only looks like a site, such as
  `price.pdf`, may get the address too
- The same check now covers the names of products, carriers, tracking numbers and Home starters; a
  long product name is cut in the middle, so that the address stays visible

## 0.1.3

- The chat no longer stays empty after the first message when another screen covered it while the
  message was being sent
- Text typed before a required sign-in stays in the field after `identify`; picked files do not
- Delivered notifications are also removed when the token closure starts returning another person's
  token without `identify` or `logout()`
- Without network the connection status no longer flickers on every attempt, and organization
  settings that failed to load are requested again once the connection is back
- The first message of a trigger is not announced a second time as a new one when the server adds
  its copy to the conversation
- A quoted AI message is signed with the same name as in the conversation
- "Back Wednesday at 9:00": the weekday keeps the case of the language

## 0.1.2

- Answers to a trigger form are saved on the visitor's contact before they are sent to the team; an
  email or phone number the server cannot accept is marked under its field and the form stays open
- A phone number without a country code gets a hint to add it, in the trigger form and the pre-chat
  form
- Documentation: App Store privacy answers and bridge examples for React Native and Flutter, in
  `Docs` and `Examples`

## 0.1.1

Security and privacy review.

- The push installation ID is new for every visitor and after a reinstall; `logout()` removes the
  previous person's delivered notifications and retries the removal of their installation at the
  next launch, return to the app or network change
- Keychain items and settings are kept per app and per `appId`: consent given to one organization
  is not carried to another
- `logout()` empties every SDK screen at once, including a chat embedded in your own screen, and
  closes the chat's own sheets
- Links: only `http`, `https`, `mailto` and `tel` reach `onOpenURL`; a link whose text names another
  site shows the real one
- Photos picked in Files are sent without metadata, videos without the location; a file that cannot
  be prepared is refused with a message
- A chat embedded in your screen keeps showing typing and streamed answers after another SDK chat
  was opened over it
- Limits on what comes from the network: image size, numbers, list and text lengths
- Files and images are loaded without cookies and without a disk cache; files of types a visitor
  cannot send are offered for sharing instead of the built-in preview
- Fixed a crash when the device clock is behind the server
- The privacy manifest declares the device ID, system boot time, email, phone number, name, photos or
  videos and search history
- A link that hides a phone number or mailbox behind the name of a site shows the real address
- If the `identify` closure returns another user's token, the previous user's conversations, drafts
  and unsent messages are dropped and never sent from the new account

Fixes.

- Crashes after the chat was closed: pull to refresh, a finished photo or file pick, an article or a
  file that was still loading
- The connection no longer stays open after a cancelled swipe back
- A photo and a text sent together in a new conversation no longer end up in two conversations
- Chat settings are refreshed when the chat is opened again; opening it on a slow network waits no
  longer than the limit
- The interface follows the language settings of the Portal
- Messages already on screen are redrawn when the Portal settings arrive late (language, colors) or
  the text size changes
- The field of a form in the chat stays above the keyboard while it is being filled in
- An `identify` closure that never returns no longer blocks the connection: the SDK stops waiting
  after 120 seconds and asks again
- A launch before the first unlock after a restart keeps the anonymous visitor, the push
  installation and the stored answers
- Delivery and read marks are sent again after a dropped connection or a refusal
- Attachments: an expired link is renewed, an error page is never saved as the file, the tapped file
  of an album is the one that opens, and files under "+N" are in the preview
- Translation: messages that need none are not asked about again, edited ones are translated anew
- Links to sections inside an article work
- A hung network request no longer holds up sending messages, `identify` and `logout`

## 0.1.0

First public version.

- Native chat screen: Home, conversation list, Help Center, AI and human agents, attachments,
  forms, product cards, message translation, conversation rating, email copy of a conversation
- Anonymous visitors and signed-in users (`identify`, `logout`), storage consent
- Push notifications through APNs, unread counter
- Proactive messages configured in the TruSend Portal
- Cart hooks for product cards (`onAddToCart`, `setShopifyCart`)
- 30 interface languages, light and dark themes, privacy manifest
