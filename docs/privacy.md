# Privacy & Data Protection

The store builds of lauschi collect nothing: no analytics, no tracking and no
accounts. Tester builds can send reports once a parent agrees, see
[Tester builds](#tester-builds).

This page is for developers. The policy for parents is at
https://lauschi.app/privacy/ and lives in the `lauschi-website` repo, so update
both when something changes.

## What the app handles

### Stored on the device

| Data | Storage | Purpose |
|------|---------|---------|
| Tiles and episodes (title, cover URL, provider ID) | SQLite (Drift) | The kid's collection |
| Playback position and progress | SQLite (Drift) | Resume where the kid left off |
| NFC tags (tag ID, tile, name) | SQLite (Drift) | Start a tile with a sticker |
| Parent PIN as a bcrypt hash | `FlutterSecureStorage` | Access to the parent area |
| Spotify OAuth tokens | `FlutterSecureStorage` | Stay connected to Spotify |
| Apple Music user token and storefront (Android) | `FlutterSecureStorage` | Stay connected to Apple Music |
| Settings and the onboarding flag | SharedPreferences | Remember choices |

### Network requests

The app talks to the providers directly, and like any server they see the
device's IP address.

| Destination | Data sent | Purpose |
|-------------|-----------|---------|
| ARD Sounds | Search words, requested shows and episodes | Search, covers and playback, no account needed |
| Apple Music | User token, search words, playback | Login, search, covers and playback, once connected |
| Spotify | OAuth tokens, search words, playback | Login, search, covers and playback, tester builds only |
| `auth.lauschi.app` | No user data, apart from the Apple token that passes through at login | Apple Music login on Android, Apple developer token, page for the Spotify player |

`auth.lauschi.app` is our own small server. It stores no IP addresses and no
login data.

### Tester builds

The builds for TestFlight and Firebase testers can report to Sentry, on its
servers in the EU. The store builds don't contain the Sentry SDK at all.

Tester builds ask once in the parent area, behind the PIN, and you can change
your answer at any time under "Über lauschi" with "Berichte an Chris schicken".
The reports contain:

- errors, network requests and the screens that were opened
- what happens in the app, with the time: tiles and episodes that were tapped,
  titles that were read aloud, how long an episode played, and search words
- the device model, the system version and the app version
- on errors, a random ID that Sentry gives each installation

They contain no account, name or email address. The titles you give your tiles
are sent as you typed them. Screen recordings have a switch of their own, which
is off by default in these builds.

### What the Spotify SDK may collect

The Spotify Web Playback SDK runs in a WebView and may send its own telemetry
to Spotify, such as a device fingerprint and playback events. We can't see or
prevent these requests, and
[Spotify's Privacy Policy](https://www.spotify.com/privacy) applies to them.

## GDPR (EU/DACH market)

### Who is responsible

With the store builds, everything stays on the device and in the parent's own
provider accounts. For the reports from tester builds we are the controller,
and Sentry processes them for us. ARD, Apple and Spotify are responsible for
their own services.

### Lawful basis

- The PIN and the playback position are legitimate interest, since the app
  needs them to lock the parent area and to resume an episode.
- The login tokens are contractual necessity, since the providers require a
  login.
- The reports from tester builds need the parent's consent, which
  `TesterNoteScreen` asks for.

### Children's data (GDPR Art. 8)

Kids tap tiles and use the playback controls, and there is no profile of them
anywhere. The store builds send us nothing about that. Tester builds send what
was tapped and played once a parent has agreed.

The Apple Music and Spotify accounts belong to the parent, and kids never log
in themselves.

### Rights of the people who use lauschi

- Uninstalling the app or clearing its storage deletes everything on the
  device, apart from backups the parent made with Google or Apple.
- Testers can have their reports explained or deleted with a mail to
  privacy@lauschi.app.
- For data at ARD, Apple or Spotify, people have to ask the provider.

## COPPA (US market)

We don't target the US at the moment. If that changes, the store builds
already collect no personal information from children and contain no analytics
or advertising SDKs.

## App stores

Both stores ask for the URL of the privacy policy. The store builds can declare
"no data collected" in Google's Data Safety section and in Apple's App Privacy
section, since nothing leaves the device for us.

Google's Families Policy and Apple's Kids Category have strict rules for
third-party SDKs, so check them before Spotify goes into a store build.
