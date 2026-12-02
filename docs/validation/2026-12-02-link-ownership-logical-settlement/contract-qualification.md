# Qualification of historical evidence

PR #121's recorded functional passes and original raw payloads remain historical evidence. They did not establish physical or power-loss durability. Its statement that a later successful verification/fsync could certify an earlier failed write is withdrawn. This follow-up does not rewrite those commands, hashes, or results.

The accepted contract is logical publication: immutable file-work outcome, verified completion proof, current ownership, no live blockers, and manifest-qualified outputs. Synchronization is a separate reported result, not a drive-cache persistence promise. Verification never flushes to repair or certify a prior error. No F_FULLFSYNC requirement is introduced.

The before-fix controls distinguish reproduced sibling-ownership deletion, lost completion outcomes, unsafe receipt admission and stale active-state behavior from tests of this selected contract. Deterministic injected faults are not physical disk-failure experiments. No UI or performance acceptance was run or claimed.
