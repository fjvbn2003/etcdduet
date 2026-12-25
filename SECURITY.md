# Security policy

Only the latest release is supported. etcdduet is experimental (0.x); fixes go
into a new release rather than being backported.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Report it privately
through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability**. Include the output of `etcdduet version` (the
tool, Python, the container runtime, the image and the etcd in it) and the
steps to reproduce.

## What etcdduet sets up

- **One secret file for the pair**, written by `etcdduet secret --host A
  --host B --out FILE` with mode 0600. It holds a private certificate
  authority's certificate, three key pairs signed by it, and a random password
  for etcd's `root` user. The authority's own key is deleted as soon as the
  three certificates are signed, so nobody can sign a fourth one with it.
  `etcdduet up` refuses a secret file that group or others can read.
  - For a third machine, `secret --extend FILE` makes a second authority,
    signs one node certificate with it and deletes its key as well. After
    `expand --secret-file` all nodes trust both authorities. Whoever holds the
    pair's secret file is `root` already, so this gives nobody a new right.
    The new file holds root's key and password too. Treat it the same way.
- **TLS on both ports, with client certificates required on both.**
  - `node.crt`: the certificate both etcd members use, valid for the two
    `--host` names, `localhost`, `127.0.0.1` and `::1`. Peers must present it
    to each other.
  - `root.crt`: a client certificate with the common name `root`. etcd takes
    the user from the common name, so whoever holds this file is `root`
    without a password. The tool uses it for everything it does. It exists
    because a learner refuses password logins (see
    [docs/design.md](docs/design.md#why-the-tool-is-root-by-certificate)).
  - `client.crt`: a client certificate without a common name, for
    applications. It opens the TLS connection and nothing more: the
    application still logs in with a user name and a password.
- **The peer port accepts the node certificate only**, by its common name
  (`allowed-cn`). Without this, any certificate of the same CA, including the
  one for applications, is let in on port 2380 (measured before the setting
  was added; scenario e16 checks the refusal). etcd's comparison of a peer
  certificate's names with the connection's source address is turned off,
  because that address is not the peer's own behind a runtime's port
  forwarding ([docs/design.md](docs/design.md#the-peer-port-takes-one-certificate)).
  So `node.key` works from any address that can reach port 2380: restrict
  that port with your firewall.
- **Authentication is on from the first start.** The lead is first started in
  a container without any network, the `root` user is created there with the
  password from the secret file (sent to `etcdctl` on standard input) and
  authentication is enabled; only then is the real container started. There
  is no moment in which the member is reachable without authentication.
- **Where the files are.** Each node keeps its copy in its config directory
  (`~/.config/etcdduet/NAME`, mode 0700): `mount/` with the certificates and
  the generated etcd configuration (files 0600, mounted read-only into the
  container), `root.pw` (0600) and `state.json` (0600). Scenario e16 checks
  the modes.
- **Nothing secret on a command line or in the environment.** The container
  gets file paths, not values. Scenario e16 searches the output of the
  commands, `inspect` of both containers and both containers' logs for the
  password and for private keys.
- **Snapshots are as secret as the data.** `etcdduet backup` and `verify
  --hash` write snapshot files into the data volume (or, with `--to`, to a
  host file of mode 0600). A snapshot contains every key, every user and the
  password hashes.

## What it does not protect

- **The two ports.** New mappings publish 2379 and 2380 on loopback.
  [Publish both on a private link](docs/operations.md#port-settings)
  (`--publish 192.0.2.1:2380:2380` binds the peer port to the address on the
  link between the two servers) and allow 2380 from the peer only, with your
  firewall. TLS with client certificates is the only thing in front of them
  otherwise.
- **`root.crt` and the secret file are the whole cluster.** Whoever reads
  either one can read and write every key and take a snapshot. Give
  applications `client.crt`, `client.key`, `ca.crt` and their own user, never
  `root.crt`. Creating users and roles is yours to do
  (`etcdduet ctl -- user add NAME --interactive=false < password-file`, then
  `role add`, `role grant-permission`, `user grant-role`); scenario e16 does
  it once.
- **The peer is trusted completely.** The follow applies whatever the lead
  sends, including the deletion of every key and of every user.
- **Tokens are etcd's "simple" tokens**: random strings the server remembers,
  not signed, valid for etcd's default of 300 seconds without use. A learner
  cannot issue them. They do not survive `promote` (the promoted node is a
  new cluster), and a request that still carries one is not refused at once:
  it hangs until the new cluster's raft index has passed the index written
  inside the token, and only then gets "invalid auth token" (measured in
  scenario e06). A client must not wait forever on such a request.
- **The JSON gateway ignores certificate identities.** A request through
  etcd's HTTP gateway with `root.crt` and no token is refused by etcd; only
  gRPC clients such as `etcdctl` are `root` by certificate (measured in
  scenario e01).
- **Certificates are not renewed by the tool.** They are valid for 3650 days
  unless `--days` says otherwise; `etcdduet status` shows the last day and
  reports DEGRADED in the last 30 days. Replacing them means a new secret
  file and setting both nodes up again; no command does this in 0.1.0 and it
  was not measured.
- **Data at rest** is not encrypted by etcdduet.
- **A bundle is checked against its own checksums only.** `etcdduet load`
  detects a damaged file (scenario e19). It does not prove where the file came
  from: the checksums travel inside it. Compare the file's SHA-256, which
  `bundle` prints, over a channel you trust.
