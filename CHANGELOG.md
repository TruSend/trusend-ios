# Changelog

## Unreleased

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
- The privacy manifest declares the device ID

## 0.1.0

First public version.

- Native chat screen: Home, conversation list, Help Center, AI and human agents, attachments,
  forms, product cards, message translation, conversation rating, email copy of a conversation
- Anonymous visitors and signed-in users (`identify`, `logout`), storage consent
- Push notifications through APNs, unread counter
- Proactive messages configured in the TruSend Portal
- Cart hooks for product cards (`onAddToCart`, `setShopifyCart`)
- 30 interface languages, light and dark themes, privacy manifest
