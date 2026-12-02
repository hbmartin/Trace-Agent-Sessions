# Historical contract qualification

PR #122's recorded 47 functional passes, source hashes and original raw payloads remain unchanged. Its version-2 identity-bound proof describes historical behavior; that proof is not portable without additional finished-transaction evidence when filesystem identities change.

New version-3 publication requires a stable completion seal after live guard-claim validation. Guard rename alone is no longer the new-format publication boundary. Tests updated for that explicit contract retain foreign-claim rejection and add interrupted/unsealed rejection; byte-identical post-publication copies are intentionally accepted.

Legacy version-2 records keep matching-identity qualification. On identity mismatch they additionally need matching final complete settlement evidence. Ambiguous interrupted legacy exports remain blocked, as selected; no automatic migration occurs.

Rollback audit logging is ancillary to separately verified restoration and completion proof. An incomplete audit log can coexist with usable logical publication, but the failed operation remains nonzero with diagnostics. This does not relax the mandatory completion seal or promise physical/power-loss durability.

A crash-child timeout, a whole-suite process-inspection timeout, an incomplete build launch and the initial frozen fixture compile failure are preserved separately. Isolated process-inspection runs passed on both candidate and exact #122 files, which does not establish an unrelated cause for the earlier failure. Final acceptance is recorded independently against the frozen candidate.
