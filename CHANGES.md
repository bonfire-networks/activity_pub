# Changes between the original implementation and the library

## Actor struct formatting

Format actor functions are now implementation dependant, fetch actor callbacks expect a formatted `ActivityPub.Actor`

## Follower collection callbacks

New callback functions `get_follower_local_ids` and `get_following_local_ids` that accepts an actor and returns a list of IDs of that actor's followers/followings

## Keys other than RSA (Ed25519, ML-DSA)

An actor's `keys` can hold more than its RSA key: an ML-DSA key is stored as two more PEM blocks (PKCS#8 private, SubjectPublicKeyInfo public) after it, in the same text. `ActivityPub.Safety.Keys.keypair_from_pem/1` picks the RSA key out of it.

`update_local_actor/2` gets a new form of params: `%{keys: pem, expect_stored_keys: old_pem}` asks to save `pem` only if the keys stored are still `old_pem`, in one statement, and to return the actor with the keys then stored. An adapter that doesn't do so saves `pem` as any other update, which is only unsafe when two requests add a key to the same actor at once.

New config: `pq_signature_level` (`"ml-dsa-44"`, `"ml-dsa-65"` or `"ml-dsa-87"`) and `mldsa_multikey_encoding` (`:base64url` or `:base58btc`).

## Other stuff

`mn_pointer_id` is now called `pointer_id` (run `ActivityPub.Migrations.upgrade/0` to rename it in a migration)