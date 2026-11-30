# VEIL

Анонимный мессенджер без обязательного номера телефона и электронной почты.

## Browser laboratory

The current browser build is an interface prototype for testing the layout and local interactions.

- Open the [VEIL browser lab](https://millerwhite.github.io/inform/).
- The prototype stores demo conversations in this browser's local storage.
- The current demo does **not** provide real device-to-device messaging, end-to-end encryption, or anonymity guarantees.

## Planned architecture

- Native iOS client (SwiftUI), installable as an unsigned IPA through Codemagic and Sideloadly.
- Nearby offline mode using Apple's MultipeerConnectivity APIs where supported.
- Internet P2P mode with a minimal signaling mechanism; no hosted message history.
- End-to-end encryption based on established cryptographic libraries and protocols.
- Local encrypted message and attachment storage.

## Important limits

A device cannot deliver messages over arbitrary distance with no internet, cellular network, radio infrastructure, or relay devices. Nearby offline communication is a separate mode with range and iOS background-operation limitations.

The browser laboratory is not a production messenger. Security and privacy claims will be made only after the actual cryptographic and transport layers are implemented and tested.
