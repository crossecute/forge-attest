# Nested Safes

When a Safe is owned by other Safes, a child cannot sign. It approves on-chain by
calling `parent.approveHash(h)`, where `h` is the parent's transaction hash. That
approval is a Safe transaction in its own right, and it is the one the child's owners
actually sign. They never sign the parent transaction.

They also cannot see it. `approveHash` stores a flag against `(owner, hash)` and never
learns the preimage. At execution the full transaction is supplied again and re-hashed.
So no on-chain state can tell a signer what `0xd4d9bdcd6dadc73a…` means. The preimage
exists only in the producer's artifact. That is what this closes.

Add to any claim:

```toml
child_safe    = "0x<the child Safe>"
child_nonce   = "7"
child_approval = "plain"   # or "preimage-suffix", below
child_network = ""     # set to also check what is queued on the child itself
expected_child_safe_tx_hash = ""   # a config error without child_safe
```

There is no artifact for the approval and no producer script writes one. Given the
parent Safe, the parent hash, the child Safe and the child's nonce, every field is
determined, so `forge-attest` constructs it. It does so in bash and in Solidity
independently, and compares the two as it does every other hash:

```
==> Nested approval (child Safe)
    child    : 0x2222AA…22FF nonce 7
    approves : 0x7f9d67d2…c115
    signs    : 0x6ca5575d…b660
  ✓ Solidity agrees with cast on the approval

 ATTESTED  …
     sign 0x6ca5575d…b660 on 0x2222AA…22FF
    valid only while 0x111CEEee…2177 nonce == 43
```

That last line is the part to read carefully. The parent hash binds the parent's
nonce. If the parent executes anything else first, every stored approval silently
stops matching, and execution fails as `GS025`, "invalid owner", with nothing in the
error pointing at the real cause.

## `child_approval = "preimage-suffix"`

Some child Safes send a longer approval: `approveHash(h)` followed by the parent
transaction, so their owners can read what they approve. On Ethereum, Safe
`0xb291…Afef` approved the Aave v4 Risk Council transaction at nonce 447 this way; its
calldata is the plain call, the selector `0xfb4e87b0`, then `abi.encode` of one
`(chainId, safe, nonce, to, value, data, operation, safeTxGas, baseGas, gasPrice,
gasToken, refundReceiver)`. The default `plain` builds only the 36-byte call, so
its hash would not match what that child executed. Set the profile to build the long
form; `forge-attest` rebuilds the suffix from the parent transaction it
has already normalised, in bash and in Solidity, and checks the two agree. The executed
approval above reproduces to the byte (`test/fixtures/nested-preimage-child-205.hex`).

`approveHash` reads only its first argument, so the suffix does not change what the
call does. It is still a claim about what `h` is, which is why it is rebuilt rather
than read: a suffix describing a different transaction from the one hashed would make
a signer who reads it approve something else. It adds 2,788 bytes of calldata for a
2,244-byte parent (the parent's data padded to whole words, plus 16 words of fields
and offsets), so it grows with the parent. The profile name is recorded as
`nested.approval` in the `--json` verdict. The selector is a constant:
the tool that writes it is not known, so a different layout needs its own profile.

**Out of scope:**

- Whether enough children approved. `approveHash` reverts with `GS030` unless the
  caller is already an owner, so a mis-aimed approval cannot silently count, but the
  tool does not tally approvals against the threshold.
- Nesting more than one level deep.
- EIP-1271 contract signatures, which produce a signature blob rather than a
  reviewable transaction.
