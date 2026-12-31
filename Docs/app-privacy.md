# App Store privacy answers

When you add the SDK, your app sends support conversations and a few identifiers to TruSend. This
page lists what to declare in **App Store Connect → App Privacy** and what to mention in your own
privacy policy. It describes what the SDK does; the answers for your app are yours to give and
depend on which features you use.

The package ships a privacy manifest (`PrivacyInfo.xcprivacy`) with the same data types, so
Xcode's privacy report for your app already includes them.

## Tracking

The SDK does no tracking: it does not use the advertising identifier, does not share data with data
brokers and connects to no tracking domains. Nothing here changes your answer to "Do you or your
third-party partners use data for tracking?". No App Tracking Transparency prompt is needed for
the SDK.

## Data types

For every type below the answers are the same:

- **Used for:** App Functionality
- **Linked to the user's identity:** Yes
- **Used for tracking:** No

| App Store Connect category | Data type             | What the SDK sends                                                                 | When it applies                                              |
| -------------------------- | --------------------- | ---------------------------------------------------------------------------------- | ------------------------------------------------------------ |
| User Content               | Customer Support      | Messages, attached files, ratings of answers and articles                          | Always                                                       |
| User Content               | Photos or Videos      | Photos and videos the visitor attaches                                             | Whenever a visitor attaches one                              |
| Identifiers                | User ID               | An anonymous visitor ID, or the user ID from the token your backend issues         | Always                                                       |
| Identifiers                | Device ID             | A random installation ID; with `setPushToken`, the APNs device token as well       | Always; the token only if you call `setPushToken`            |
| Contact Info               | Email Address         | The email a visitor enters in a chat form or asks a copy of the conversation to     | If your organization asks for an email or sends copies       |
| Contact Info               | Phone Number          | The phone number a visitor enters in a chat form                                   | If one of your forms has a phone field                       |
| Contact Info               | Name                  | The name a visitor enters in a chat form                                           | If one of your forms has a name field                        |
| Usage Data                 | Product Interaction   | The screen name you pass to `setScreen`, article views, proactive messages shown   | If you call `setScreen`, use the Help Center or triggers     |
| Search History             | Search History        | Help Center searches and questions to the AI                                       | If the Help Center is enabled                                |
| Diagnostics                | Other Diagnostic Data | OS version, app version and device model with a message; app version on connection; reports of SDK errors | Always                                 |

If you call `setShopifyCart`, TruSend reads the cart to answer questions about it: decide whether your
use belongs to **Purchases → Purchase History**.

Not collected by the SDK: location (photos are sent without their metadata, videos without the
location), contacts, health, financial and payment information, browsing history, the advertising
identifier, crash and performance data.

A report of an SDK error says what failed, in which SDK and OS version and on which device model. It
is not linked to the visitor; the type above is, because of what goes with a message. See
[Data the SDK handles](../README.md#data-the-sdk-handles) for when reports are sent and how to turn
them off.

Apple lets you leave out data that meets all of its conditions for optional disclosure, for
example data a person enters occasionally in a support form. Whether your use meets them is for
you to judge; when in doubt, declare the type.

## Required reason APIs

The manifest declares the two the SDK uses, so you do not add anything for them:

- `UserDefaults` (`CA92.1`): the storage consent decision and a few interface choices
- System boot time (`35F9.1`): measuring how long a message stayed on screen before it counts as read

## Info.plist

- `NSCameraUsageDescription`: needed for the Camera item in the attachment menu
- `NSPhotoLibraryAddUsageDescription`: needed for "Save Image" in the image viewer

Picking photos uses the system picker and needs no permission. The SDK never asks for the
notification permission: your app does.

## Your privacy policy

Your policy should tell users that support conversations in the app are handled by TruSend on your
behalf. A paragraph you can adapt:

> Customer support in this app is provided with TruSend (trusend.ai), which processes your messages
> and attachments on our behalf, together with your visitor or account identifier, a random
> identifier of the app installation, the version of the app and of the operating system, your
> device model and the screen you wrote from. Replies may be written by an AI agent. If you allow
> notifications, a reply is announced by a push notification delivered by Apple; it shows the text
> of the reply only if we have enabled that.

Check the wording against your own policy before publishing. TruSend acts as your processor: the
terms are in the Data Processing Agreement at [trusend.ai/dpa](https://trusend.ai/dpa), the
providers it uses are listed at [trusend.ai/subprocessors](https://trusend.ai/subprocessors), and
the company behind it is named at [trusend.ai/legal](https://trusend.ai/legal).

## Consent to storage

Until the visitor consents, the SDK keeps the anonymous visitor only in memory. If consent is
enabled for your organization, the chat asks for it; if your app has its own consent screen, pass
the decision with `TruSend.setConsent(_:)`. See
[Data the SDK handles](../README.md#data-the-sdk-handles) for what is stored and where.
