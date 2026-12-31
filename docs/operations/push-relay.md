# The push relay

The phone apps can only be reached with their maker's Apple and Google keys. A server
without those keys sends its notifications through a push relay: an install that holds the
keys and runs core in relay mode. What it receives of a notification, and that it stores
none, is in `Platform.Push.RelayServer`.

## On the relay

Two settings, set together. A container that is running reads them only when it is made
anew, not on a restart.

| Setting | Value |
|---|---|
| `PUSH_RELAY_SERVER` | `true` |
| `PUSH_RELAY_REGISTRAR_SHA256` | SHA-256, 64 hex characters, of the secret Burrow Cloud registers servers with |

`PUSH_RELAY_RATE_PER_MINUTE` changes how many notifications one server may send in a minute
(1,200). `Platform.Push.RelayRegistration.set_rate/2` gives a single server another number.

Check first that the relay has both keys: `Platform.Push.APNs.configured?()` and
`Platform.Push.FCM.configured?()`.

A server is registered with its address, and its notifications must name exactly that one
(`Platform.Push.Notification.install_host/0` there). Otherwise they are refused with 409
`host_mismatch`. That is also true for a server registered by hand.

## On a server

A server linked to Burrow Cloud gets the relay's address and its credential over the link.
Nothing has to be set. Another server needs both from one place: `PUSH_RELAY_URL` and
`PUSH_RELAY_CREDENTIAL`, or the vault entries `push-relay-url` and `push-relay-credential`.
They win over the link, so remove them from a server that is to use it.

To check address, credential and connection without a phone, send `{"notifications": []}` to
`/api/push-relay/v1/notifications` with the credential as bearer. 200 `{"results": []}` is
the good answer, 401 means the credential isn't valid. The address isn't checked by it.

## Log lines, `[PushRelay]`

| Line | Meaning |
|---|---|
| `relay refused this server: credential not valid` | 401. Burrow Cloud makes a new credential, at most once an hour |
| `relay refused this server: address not registered` | 409. Burrow Cloud registers the address it has on record |
| `given up after 6 tries` | the relay was away or busy for about two minutes; the notification is lost, the message is in Burrow |
| `N notifications dropped` | more than 256 waited for the relay |
| `half-configured` | a source holds only an address or only a credential, and is skipped |
