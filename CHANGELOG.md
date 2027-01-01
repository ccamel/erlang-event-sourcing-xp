# erlang-event-sourcing-xp changelog

## [5.0.0](https://github.com/ccamel/erlang-event-sourcing-xp/compare/v4.0.0...v5.0.0) (2027-01-01)


### ⚠ BREAKING CHANGES

* **kernel:** es_kernel_aggregate_sup:ensure/4 is removed. Submit
commands through es_kernel:dispatch/1,2. Handle resolution_capacity_exceeded
and waiter_capacity_exceeded as resolution_failed before transmission.
* **kernel:** dispatch/1 now uses the finite dispatch_timeout policy
(default 5000 ms). Use dispatch/2 with #{timeout => infinity} to opt out.
Replace es_kernel_aggregate:execute/2 and manager dispatch calls with
es_kernel:dispatch/1,2. Worker loss after sending is reported as
{unknown, {transmission, {worker_down, Reason}}}.
* **kernel:** replace es_kernel_app environment getters with
es_kernel_instance:current/0 and es_kernel_instance:store/1. Dispatch
through es_kernel:dispatch/1 instead of starting workers manually. Set
inactivity_timeout instead of timeout and restart to apply changes.
* **kernel:** dispatch/1 and aggregate calls now return one of six
command outcomes instead of ok or {error, Reason}. Match committed,
already_committed, accepted_noop, rejected, failed or unknown. Use
wrong_expected_revision for append conflicts, including over HTTP.
* **kernel:** Event stores must implement head/1, global_head/0,
command_committed/2, read_stream/3 and read_all/2 alongside append/3.
Replace tuple contexts with es_kernel_store:new/1 or new/2. Replace
backend folds and retrieve_events/3 with page reads or bounded kernel
fold/5 and fold_all/4 using two-argument reducers and an explicit seed.
Use validate_batch/3 instead of validate_append/3.
* **store_file:** give one VM exclusive use of the directory on a local
filesystem supporting atomic replacement. Stop the host and back up
existing logs before switching. Use one command ID per nonempty batch;
logs that reuse an ID in separate batches of a stream are rejected.
Handle invalid_batch, command_already_committed, wrong_expected_revision
and outcome_unknown on direct appends.
* **store_mnesia:** use fresh local ram_copies on one authoritative node.
Stop the host, back up the old tables and discard derived state before
switching formats. Call journal operations outside transactions and
supply one command ID per batch. Direct appends now reject invalid
batches, duplicate commands and conflicting revisions separately.
* **store_postgres:** stop the host, back up the database and use a fresh
journal, snapshots and checkpoints. Existing event tables without
command_id are rejected. Use one command ID per batch and handle
invalid_batch, command_already_committed, wrong_expected_revision and
outcome_unknown on direct PostgreSQL appends.
* **store_ets:** stop the host and discard the old volatile tables,
snapshots and checkpoints before starting a fresh journal. Use one
command ID per batch and handle invalid_batch, command_already_committed
and wrong_expected_revision on direct ETS appends.
* **contract:** snapshot envelopes, store callbacks and es_kernel_store snapshot functions
change (has_snapshot_store/1, store_snapshot/2, load_snapshot/3). snapshot_store no longer
defaults to es_store_ets; configure it to keep saving snapshots. Snapshots are not read on
rehydration, and previously stored snapshots are unreadable and must be considered disposable.
* **contract:** stop the host and back up the journal. Use fresh stores,
snapshots and checkpoints or convert offline. Old journals are rejected;
roll back code and data together. Wrap descriptors in #{domain => D}.
Return accepted or rejected decisions, wrap runtime results in ok or
error, and replace event_type callbacks with versioned event messages.
Use es_contract_event_envelope:new/4 for appends and read headers, data
and metadata separately in projections. Update QuickJS guests to return
accepted or rejected instead of events or error.
* **contract:** replace es_contract_command:new/6 with new/3 and wrap
its result with es_contract_command_envelope:new/2 or new/3 before
dispatch. Supply an explicit schema version, omit command sequence and
move tags into metadata. Use headers.command_id and headers.recorded_at
for event provenance instead of reading them from metadata. Direct
writers should use es_kernel_store:new_event/6 instead of new_event/8.
* **contract:** replace es_kernel_registry:domain() with
es_contract_domain:descriptor() and depend on es_contract directly.
Starting a store or es_runtime_wasm no longer starts es_kernel. Start
es_kernel explicitly after the selected adapters.
* **kernel:** use id for commands and events
* **kernel:** add command IDs and trace them in event metadata

### Features

* **contract:** make snapshots optional and versioned ([cf34f85](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cf34f85c41b4385cf1d3209b1f67d47523e71377))
* **contract:** separate versioned commands from delivery envelopes ([8517cf5](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8517cf52bcc7f4feb1c9fac8202f40f782acdf1a))
* **contract:** version journal events and separate decisions from execution failures ([d5a4e30](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d5a4e30c565c69461644b859a11cd0fe24eabf09))
* **demo:** add an interactive unkernel desktop ([928356f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/928356ff6bd7c248d4faa0ac6a9d2a6571fdd98f))
* **kernel:** add command IDs and trace them in event metadata ([d7f9853](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d7f98534dca1972d214ebdbdd300f6340ed3a878))
* **kernel:** bound snapshot work outside aggregate workers ([0445d57](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0445d577764e582efc293ee0735c35b9089fdc31))
* **kernel:** confine aggregate execution to one recoverable kernel instance ([a9b811b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a9b811b549c6075b42fb3887240f3214a8d0428b))
* **kernel:** deduplicate committed commands on retry ([03e0a2f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/03e0a2f1bc95ecdb47a466b3ae0deae9464e1b74))
* **kernel:** dispatch commands directly to worker incarnations ([0eaa185](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0eaa185adee3bcd430e39484739ccf6697a9ab71))
* **kernel:** drain aggregate workers before orderly shutdown ([c396fcc](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c396fccfc14f0e57f857a88220a3f35d89f1835f))
* **kernel:** isolate and bound shared aggregate resolutions ([e60ba1c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e60ba1c62596100b7165b703868ce741af0088a6))
* **kernel:** replay bounded journal pages from compatible snapshots ([93a2fd3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/93a2fd3562d8c48bab7f39df3ab0c99f7306ae86))
* **kernel:** report command outcomes before materializing committed events ([04b93ba](https://github.com/ccamel/erlang-event-sourcing-xp/commit/04b93baa2663cccbaa4202f857187558d38ec96c))
* **projection:** decouple journal wake-ups from checkpoint progress ([acb9eb6](https://github.com/ccamel/erlang-event-sourcing-xp/commit/acb9eb6c502da138574acb01c6d09c8e10e9a850))
* **store_ets:** publish command batches atomically and expose bounded journal reads ([6725745](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6725745a3e0ff74ffed9766c3164a6dc388da9d8))
* **store_file:** fence journal replacement across caller and owner death ([d3e6ace](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d3e6acecd25f1cf4316172cf392c1a4fcf09f098))
* **store_mnesia:** recover journal heads from immutable transactional rows ([c0f01b4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c0f01b478f575fa4a64cd8bbaed8bd2cbbe09dc0))
* **store_postgres:** bind journal commits to exclusive caller-owned transactions ([6d0283f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6d0283f6f96b22f2b84f665ea0ee37f6ee858b5f))


### Bug Fixes

* **kernel:** avoid blocking dispatch across aggregates ([8fa5674](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8fa5674cb2ce46697eb8682385f8db9b589d4c26))
* **skills:** align verification and commit instructions ([2c80d38](https://github.com/ccamel/erlang-event-sourcing-xp/commit/2c80d38ee6136e260538b11ed08d6cfa087f38da))
* **store_postgres:** isolate snapshot sessions from journal transactions ([f0789e4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f0789e4192eeb9095abed3e8418b4517e5c2f6ba))


### Documentation

* **bench:** record the four-backend performance baseline and reproduction commands ([d1e9a79](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d1e9a79e4dae02e20c6dab165deb453f56a177e1))
* **readme:** add powered by unkernel badge ([d6b0bfc](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d6b0bfc06309d6e70589f5499d905e64cf967064))
* **README:** clarify snapshot retention ([895d703](https://github.com/ccamel/erlang-event-sourcing-xp/commit/895d703eac2d1a318c4015c646171b6c885d85d2))
* **readme:** highlight execution guarantees and storage benchmarks ([cfdfe19](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cfdfe1907a746d5b5e9827c9b5d3a5f6efb8c6f1))
* **readme:** refresh project introduction and live demo description ([d467cd3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d467cd33db141e209e957905f762bab78e50dc8f))


### Refactors

* **contract:** extract shared event sourcing contracts into es_contract ([e54cd8a](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e54cd8ab1f6d44714db1593452ff1f9557649393))
* **kernel:** use id for commands and events ([c5c3178](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c5c3178e429fc8c6b9970baa08f22dced1e1f656))
* **project:** resolve Elvis lint violations ([1cd93b2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/1cd93b23f62d0bce1bb8f62e06820e52b5dc8126))


### Tests

* **bench:** exercise publication, membership, horizons and bounded replay under contention ([5444297](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5444297c204936a91b2ebfe90a9ef907ed29753d))
* **bench:** isolate benchmark journals and verify both views against publication replies ([e2b09aa](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e2b09aab053fb8a224d89e1a0791d4cfa61aa627))
* **bench:** measure synchronized workers with per-outcome latency histograms and VM counters ([76eb1e6](https://github.com/ccamel/erlang-event-sourcing-xp/commit/76eb1e6d88d8800ce0de9f08f77d7da3881a3a82))
* **demo:** smoke packaged HTTP and guest projection ([65e4bb1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/65e4bb1b9b2e8fc76ce41f3ae2c752f760f078cb))
* **xp:** verify assembled replay across storage backends ([5095c8a](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5095c8adb4d320e4cbefdef30aec2af9ba4b16fe))


### Build System

* **bench:** expose benchmark profiles, scaling summaries and raw JSON through just ([0de2906](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0de2906292d8791d626c830b6219d3f5662e8bb7))
* **bench:** generate baseline reports with Copilot ([4147981](https://github.com/ccamel/erlang-event-sourcing-xp/commit/41479816ce573119521d3fb4914b0bd91819c657))
* **commitlint:** define the bench scope and reserve feat for library capabilities ([12c0e03](https://github.com/ccamel/erlang-event-sourcing-xp/commit/12c0e031cd4359ec1557f9c5e2f95fef9e22bd23))
* **commitlint:** enforce commit conventions ([b4dfab1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b4dfab11174cbd76f30f1aadd7b9ab38468b3bb2))
* **demo:** fetch satellite RPM from Fedora mirror ([79005d9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/79005d969bf53ec855e4781554d89469414bdd43))
* **deps:** bump actions/upload-pages-artifact ([b510baa](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b510baace33e4eb7927a042e775de30f90560cfe))
* **deps:** bump astral-sh/setup-uv ([8ca11eb](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8ca11ebd888b8d63b87bdeb0724b5f1f39de5791))
* **deps:** bump codecov/codecov-action ([c8641a7](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c8641a75d4a02f65cc003cf0303d345a4e0d68a0))
* **deps:** bump docker/login-action ([7c84e21](https://github.com/ccamel/erlang-event-sourcing-xp/commit/7c84e21c79cab00be2c79e20a8436babd4a04d1d))
* **deps:** bump the github-actions group across 1 directory with 2 updates ([a6d02c2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a6d02c258977146381769123273ae4966a05db43))
* **deps:** bump the github-actions group across 1 directory with 2 updates ([792c42f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/792c42f9a07c06005122fd8abd5585005dcf98ab))
* **just:** add local build and preview recipes for browser demo ([0802d50](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0802d50bed7f1ade507f7096a46158c1d65475f3))
* **just:** automate packaged verification with PostgreSQL ([9b03f35](https://github.com/ccamel/erlang-event-sourcing-xp/commit/9b03f3501a333f05626f8983025c251bb46c538d))
* **just:** centralize local and CI quality gates ([d5f47a8](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d5f47a845e504bedb38a28a42002f06ee4822338))
* **just:** expose packaged smoke test ([28cb844](https://github.com/ccamel/erlang-event-sourcing-xp/commit/28cb844f2463eadacffbd645abf265cde0296dcb))
* **just:** run commit lint through just ([ac744f2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/ac744f2b7bc90d5b6d039c5614d566f9fcb2498e))
* **project:** expose commit lint via rebar3 ([53f55ca](https://github.com/ccamel/erlang-event-sourcing-xp/commit/53f55caf050bbd91e1aed07792f6fa8aab5f0a44))
* **project:** expose spelling checks locally ([d48c0c2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d48c0c2f7b6073b6410b2cf084cafd4db3ae696f))


### Continuous Integration

* **project:** allow intentional typo in codespell ([9bc4681](https://github.com/ccamel/erlang-event-sourcing-xp/commit/9bc468123a435a9617a64d0251c09991e73ef0a8))


### Chores

* **release:** reserve changelog updates for release automation ([eb3c62c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/eb3c62c8234a42cd53b2daa49b0e7f55b0175911))
* **skills:** define commit conventions ([12f62c2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/12f62c251ed9178942b106e8f4f012302ff2b302))
* **skills:** strengthen event sourcing skill review checklist ([40cb9c0](https://github.com/ccamel/erlang-event-sourcing-xp/commit/40cb9c09f08074cec5c42b27036658ed0142b5b4))

## [4.0.0](https://github.com/ccamel/erlang-event-sourcing-xp/compare/v3.2.0...v4.0.0) (2026-11-04)


### ⚠ BREAKING CHANGES

* **kernel:** replace runtime => wasm, engine => quickjs with
runtime => es_runtime_wasm_qjs. Start es_runtime_wasm before use and
move wasm_scratch_dir configuration from es_kernel to es_runtime_wasm.
* **kernel:** backend append/2 becomes append/3, kernel append/3 becomes append/4, and successful
appends return {ok, NewSequence}. Expected sequence 0 denotes an empty stream; event batches must be
contiguous starting at ExpectedSequence + 1.

### Features

* **kernel:** enforce optimistic event appends ([eb4be32](https://github.com/ccamel/erlang-event-sourcing-xp/commit/eb4be32de3d2bf4f7a9f84381bb1bf48d86ffa65))
* **kernel:** support pluggable domain runtimes and optional WASM ([d6b516b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d6b516b84f0138fe867c687bc9772cba8aeee311))
* **xp:** expose projected account balances ([5544d01](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5544d01a18bf13ef3a4c045143f339e7e4ae0588))
* **xp:** serve account reads from the balance projection ([9667c97](https://github.com/ccamel/erlang-event-sourcing-xp/commit/9667c9739b86e4488446810cbb2672dbd5dee741))


### Bug Fixes

* **runtime:** rename default WASM cache directory ([cb3e590](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cb3e590ea13239e127513fd7e21d1120c9689444))
* **xp:** supervise balance projection with its view ([032f186](https://github.com/ccamel/erlang-event-sourcing-xp/commit/032f18603dbd0b120bcc5164efdc18c8c53a6c25))


### Documentation

* **kernel:** align source comments with current contracts ([065e30d](https://github.com/ccamel/erlang-event-sourcing-xp/commit/065e30de4cc2a3d97f7112cc652964e842615f02))
* **runtime:** document runtime extension and WASM migration ([9470c45](https://github.com/ccamel/erlang-event-sourcing-xp/commit/9470c45ad58fee9c62cb6c13292fe63769720384))
* **xp:** document projected account balance endpoint ([eebca9c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/eebca9cf0d75a3d807ee6812e247c256b5513a3b))
* **xp:** document projection-backed account reads ([edc3d75](https://github.com/ccamel/erlang-event-sourcing-xp/commit/edc3d75235f0f9c8ab15b71a39d03743dcc18ba4))


### Tests

* **store:** cover optimistic append failure paths ([987cc87](https://github.com/ccamel/erlang-event-sourcing-xp/commit/987cc8789e5fea8e55f936906a78fc82d401a7c8))
* **xp:** cover projected account balances ([00b6003](https://github.com/ccamel/erlang-event-sourcing-xp/commit/00b6003f4ee856950f8d6478e630c4b284e006e8))
* **xp:** cover unset projection position ([dece3ef](https://github.com/ccamel/erlang-event-sourcing-xp/commit/dece3ef69789e143ca1626936fff5034560a68c5))
* **xp:** wait for projected account reads ([b9c3c35](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b9c3c35b1090418027dda0708751be3f0eb2fdc6))


### Build System

* **deps:** bump actions/setup-node ([532c8fd](https://github.com/ccamel/erlang-event-sourcing-xp/commit/532c8fdef94553cb17f0a963b63d2e3a3aca7b1f))
* **deps:** bump astral-sh/setup-uv ([3f40917](https://github.com/ccamel/erlang-event-sourcing-xp/commit/3f4091712042351dbd3f936685ea67a34644f97e))
* **deps:** bump cycjimmy/semantic-release-action ([65e5427](https://github.com/ccamel/erlang-event-sourcing-xp/commit/65e542776a7261a814c3930677dedc55208eb089))
* **deps:** bump cycjimmy/semantic-release-action ([a74d570](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a74d570e119bce9f21d35d45045d4c5d7f4e0d81))
* **deps:** bump docker/login-action ([08e881e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/08e881ef74377dad47232fabd21c7ba2ca43cebb))
* **deps:** bump the github-actions group across 1 directory with 2 updates ([aaf796b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/aaf796b30e90dd69210dd171bad5915a143ce908))
* **deps:** bump the github-actions group with 2 updates ([e708e0b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e708e0b0070df523e89181bb24fedc25a01cd89b))
* **deps:** bump the github-actions group with 2 updates ([c2871a1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c2871a1c5db0d995e14ae1d66e26a496ae0e03ff))
* **project:** consider app test files for formatting ([5e398d2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5e398d283f7fbc4e4a63a83da1049e0ac37701e1))

## [3.2.0](https://github.com/ccamel/erlang-event-sourcing-xp/compare/v3.1.0...v3.2.0) (2026-09-28)


### Features

* **store_psql:** add PostgreSQL event and snapshot store ([599ae57](https://github.com/ccamel/erlang-event-sourcing-xp/commit/599ae573426460c2349945dbb1e624e5868ca5ec))
* **store_psql:** expose indexed event metadata ([f41c67f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f41c67fe8fe62da3752e9dca547eaae0461ad729))
* **xp:** add bank account HTTP API ([40cbbab](https://github.com/ccamel/erlang-event-sourcing-xp/commit/40cbbabd10974cb40710807d71870a82861077fa))
* **xp:** use PostgreSQL event storage ([b216ceb](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b216cebe8d2cbee556ca9ce73442efe9bf8a4e4b))


### Documentation

* **README:** describe PostgreSQL event indexes ([cfb2a92](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cfb2a92b2174b17f5ecac03f4551ee6163649d34))
* **README:** document Docker deployment ([d1eeb0d](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d1eeb0dd1a3869e4aefa551003c2ceb19b441d6a))
* **README:** document PostgreSQL persistence ([34e5301](https://github.com/ccamel/erlang-event-sourcing-xp/commit/34e5301c3a37134e20a9636a1ecd100cc1036806))


### Tests

* **store_psql:** cover PostgreSQL store contract ([69ddd3e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/69ddd3e507d1339d3fe9b43891ee653116e5c951))
* **store_psql:** cover PostgreSQL store edge cases ([8b7f6ae](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8b7f6ae5a297a13e94189f65f4e9e5d388d60028))
* **store_psql:** verify indexed event metadata ([8e61762](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8e61762ba5330c396e0ec788c19697cf29f25ef9))


### Build System

* **deps:** add cowboy v2.19.0 ([99cb0e5](https://github.com/ccamel/erlang-event-sourcing-xp/commit/99cb0e578983bf0556c4a51dc3cc5f322984e623))
* **deps:** add epgsql PostgreSQL driver ([8f2fee8](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8f2fee8c5a621fb590010823280b816fe0390bd6))
* **deps:** bump benoitc/erlang_wasm from v0.2.2 to v0.5.0 ([426ae0f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/426ae0fe46df0ad776a8f2b32e36a0708e87f4e7))
* **deps:** bump the github-actions group with 2 updates ([45d9c31](https://github.com/ccamel/erlang-event-sourcing-xp/commit/45d9c3142ce8073f641fae382b27ed2615d81339))
* **docker:** add Docker image and Compose configuration ([83b8d5b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/83b8d5b08b967ec6e31da4a2ce0e802354c0e148))
* **docker:** add persistent PostgreSQL service ([c18f0b1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c18f0b1e1d83f9421894aa5d9c25360e155e330a))
* **just:** add Docker recipes ([4082ac3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/4082ac376aa1129491d310df5ad505bce66031fe))
* **nix:** declare Just to dev shell ([83a6885](https://github.com/ccamel/erlang-event-sourcing-xp/commit/83a68856358be01f448a25afeb48ef954e7fc6a0))
* **project:** add Justfile development commands ([4635ade](https://github.com/ccamel/erlang-event-sourcing-xp/commit/4635ade33e6d95c54332fda43aa445d023d43a45))


### Continuous Integration

* **workflow:** add build-docker workflow ([408b145](https://github.com/ccamel/erlang-event-sourcing-xp/commit/408b1457e891936563c21ee3720621a6e78723c9))
* **workflow:** add lint-dockerfile workflow ([6ecc15e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6ecc15e91dbd96cdbbad58b58155d3816fd9ce62))
* **workflow:** add publish-docker-image workflow ([6a1587d](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6a1587d3e6933b929a82b0523c55ae1d14d4ecb9))

## [3.1.0](https://github.com/ccamel/erlang-event-sourcing-xp/compare/v3.0.0...v3.1.0) (2026-09-24)


### Features

* **kernel:** define the event append notification contract ([c43a591](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c43a591cabdeabebba957c1e027a517e8225720b))
* **projection:** consume append notifications to wake runners ([2b91532](https://github.com/ccamel/erlang-event-sourcing-xp/commit/2b915326bf1269c30617e0f657af5c0c1b294c56))


### Bug Fixes

* **store_ets:** make stop idempotent ([#80](https://github.com/ccamel/erlang-event-sourcing-xp/issues/80)) ([b62f502](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b62f5021aec946ac07f86ab6f482e4f055934eaf))


### Documentation

* **README:** add domain runtime roadmap ([aba37e3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/aba37e312e8c2c8303dfa2a9a69cfe3c8dd477df))
* **README:** document append-driven wakeups ([6260ccd](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6260ccdce02868e8050f647d19c4ea7ce5fbdc17))


### Tests

* **projection:** cover wakeups and pg recovery ([16f77c9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/16f77c9d26388d7728b407313909417fd42e74f0))


### Build System

* **deps:** bump astral-sh/setup-uv in the github-actions group ([013f43c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/013f43cd1cda07ff062ae760aee6359c33054cca))
* **deps:** bump codecov/codecov-action in the github-actions group ([#81](https://github.com/ccamel/erlang-event-sourcing-xp/issues/81)) ([fe5ed45](https://github.com/ccamel/erlang-event-sourcing-xp/commit/fe5ed4585cf978618247d21010e3be88dc36816e))
* **deps:** bump codecov/codecov-action in the github-actions group ([#83](https://github.com/ccamel/erlang-event-sourcing-xp/issues/83)) ([ecd5dba](https://github.com/ccamel/erlang-event-sourcing-xp/commit/ecd5dba34ef5e5c641e7ac14ab7b8c8ee07ec933))

## [3.0.0](https://github.com/ccamel/erlang-event-sourcing-xp/compare/v2.0.0...v3.0.0) (2026-09-17)


### ⚠ BREAKING CHANGES

* **projection:** separate live and continuous consumption

### Features

* **kernel:** add WASM/QuickJS aggregate domains ([41e6d43](https://github.com/ccamel/erlang-event-sourcing-xp/commit/41e6d4399c15cf7e30de20f7c0d3edf9d2008bd3))
* **projection:** add file-backed checkpoint store ([16a5c75](https://github.com/ccamel/erlang-event-sourcing-xp/commit/16a5c7517cb15be3117dc5539a0ea90e89de4527))
* **xp:** add promotion campaign wasm demo ([a032144](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a03214492c06c9f006d16729ae2f52553a9d6a85))


### Bug Fixes

* **kernel:** address code review feedback on test implementation ([7ff425a](https://github.com/ccamel/erlang-event-sourcing-xp/commit/7ff425a6fc5d8ada3a49471029296424791f83a5))
* **kernel:** harden ETS start/stop against TOCTOU races in snapshot stub ([e1bdabf](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e1bdabfc645dc378dcd3925b6a979ac167976dd7))
* **projection:** scope checkpoint table config to es_projection ([40928c6](https://github.com/ccamel/erlang-event-sourcing-xp/commit/40928c6c8f144891ce731bec60a242b7a7aeeaa9))


### Documentation

* **projection:** document checkpoint recovery contract ([27fb2c4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/27fb2c47696fd8aa52ebd91fec7f184fb4ee95ee))
* **README:** add Nix badge ([dd56829](https://github.com/ccamel/erlang-event-sourcing-xp/commit/dd56829445a5d6ce920b97d13bae9f5296eb8181))
* **README:** document file projection checkpoints ([c43a640](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c43a6404f1eabaaa48a2a9e3c1cff0f9e8a8a293))
* **README:** include WASM domain integration details ([d56748c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d56748c575be484799f7fe6bfc0a9ad4c5f4c8b4))
* **README:** update badges to lint-erlang.yml, build-erlang.yml, and test-erlang.yml ([7658363](https://github.com/ccamel/erlang-event-sourcing-xp/commit/7658363d2c5168580c4eacda79899571ee5cac71))


### Refactors

* **projection:** separate live and continuous consumption ([978f070](https://github.com/ccamel/erlang-event-sourcing-xp/commit/978f0700e556a66063a51251d580126d383a6b2f))
* **script:** use lists:nthtail for marker scanning ([c2daf0f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c2daf0f644401180782f75d01cd4d45a978eb604))


### Performance Improvements

* **store_mnesia:** cache Mnesia table names at startup ([6ee16b4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6ee16b4ef75ae69029df4e3587ad0419654e5288))


### Tests

* **kernel:** cover WASM/QuickJS aggregate domains ([2fb1740](https://github.com/ccamel/erlang-event-sourcing-xp/commit/2fb17408779a3792edea05d5f571bdc74f3d5a1f))
* **projection:** cover consumer recovery semantics ([1750069](https://github.com/ccamel/erlang-event-sourcing-xp/commit/1750069a2e063bafdea776617cd1a6721f45b71d))
* **projection:** cover persistent file checkpoints ([520cd69](https://github.com/ccamel/erlang-event-sourcing-xp/commit/520cd69f83eb41e51b6d5e920657fb22f41c5b44))
* **store_mnesia:** cover post-start environment changes ([d43d976](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d43d976487979d744c34ebc571574540d8076029))


### Build System

* **deps:** add benoitc/erlang_wasm v0.2.2 ([0972e90](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0972e9080d73deca471933ffff2177c277259318))
* **deps:** bump actions/cache from 5 to 6 ([b8abc96](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b8abc96307ef37001f491b726faecd9ecb16f5a7))
* **deps:** bump actions/checkout from 6 to 7 ([a593ad2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a593ad2d19bb33598bc03cb9a4cddd11241ced30))
* **deps:** bump astral-sh/setup-uv from 8.3.2 to 10.0.1 ([b7a4623](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b7a4623913b4614069878c3971358983c2f031b6))
* **deps:** bump codecov/codecov-action from 6 to 7 ([558d685](https://github.com/ccamel/erlang-event-sourcing-xp/commit/558d685bc76afdf852393dd692663dfee4b8dbcc))
* **deps:** bump DeterminateSystems/nix-installer-action ([13139ee](https://github.com/ccamel/erlang-event-sourcing-xp/commit/13139ee1e5380fc433d14f517ce60b27b2434fff))
* **deps:** bump Erlang / OTP from 27 to 29 ([949d520](https://github.com/ccamel/erlang-event-sourcing-xp/commit/949d520aa17f0490e13cf3f3eaedee1f51b67ae9))
* **deps:** bump rebar3 from 3.24 to 3.27 ([c24f7f7](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c24f7f7a6345a28fd5bd2020c22d25e1741a1f8e))
* **deps:** bump rebar3_lint to 5.0.4, erlfmt to 1.8.0 ([c6337f0](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c6337f027dc1061a85f1efb08bdcd1444bdb21ea))
* **deps:** bump the github-actions group with 5 updates ([96924b5](https://github.com/ccamel/erlang-event-sourcing-xp/commit/96924b5732f31c2461da3c28b1aedca908eae66c))
* **deps:** expose actionlint, nodejs and uv to nix dev shell ([f77c5ed](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f77c5ed9145471d96a042851b448a573c20638bf))
* **deps:** expose Erlang language platform to nix dev shell ([c6bb709](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c6bb709e4d479cdfa251dde6a7a90e8582eaa02a))
* **project:** add Nix dev environment ([c157070](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c157070c971219d1e2ec60cf11b76ffdb51c6f94))
* **project:** add Nix stuff to gitignore ([e717196](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e717196d4b9cba8b503239129d44658306f84086))


### Continuous Integration

* **dependabot:** tune dependabot ([359eacd](https://github.com/ccamel/erlang-event-sourcing-xp/commit/359eacd419a18664cc60b771e3504da64fcd63fd))
* **worfklow:** add lint-skills workflow ([0d1d868](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0d1d8682fbb22ed100eb0eb135e5f2a77d85ceba))
* **workflow:** add lint-github-actions workflow ([6fdc170](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6fdc17008ea68f4955c511d4c871bfdc4ad74606))
* **workflow:** add lint-nix workflow ([785ca61](https://github.com/ccamel/erlang-event-sourcing-xp/commit/785ca6198a513b2496f98b8195f5e1641f2fae9b))
* **workflow:** enforce least-privilege GITHUB_TOKEN permissions on build-erlang job ([#66](https://github.com/ccamel/erlang-event-sourcing-xp/issues/66)) ([a301bbe](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a301bbed1935cae40cc767e51e437ab6a36a5053)), closes [#2](https://github.com/ccamel/erlang-event-sourcing-xp/issues/2)
* **workflow:** fix GitHub Actions shell lint errors ([fe49704](https://github.com/ccamel/erlang-event-sourcing-xp/commit/fe49704a3427edcd118a09117ed1899690b652cd))
* **workflow:** implement the one-job-per-workflow cutover ([5894999](https://github.com/ccamel/erlang-event-sourcing-xp/commit/58949996003fa94ae7441571fc4927a3f263326b))
* **workflow:** pin GitHub Actions ([01b1b16](https://github.com/ccamel/erlang-event-sourcing-xp/commit/01b1b16e71f21cbbc04787388bf61d127460a037))
* **workflow:** restrict GITHUB_TOKEN permissions to least privilege ([#67](https://github.com/ccamel/erlang-event-sourcing-xp/issues/67)) ([67d6b63](https://github.com/ccamel/erlang-event-sourcing-xp/commit/67d6b630e3aee4e207d4df4df11e0e04bbe7e93c)), closes [#1](https://github.com/ccamel/erlang-event-sourcing-xp/issues/1)


### Chores

* **skills:** migrate Erlang OTP agent to skill ([7eba08e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/7eba08e8327eb4b30fc46cf24cef747fb8160cc2))

## [2.0.0](https://github.com/ccamel/erlang-event-sourcing-xp/compare/v1.1.0...v2.0.0) (2026-05-09)


### ⚠ BREAKING CHANGES

* **kernel:** change event store behavior to return result tuples
* **kernel:** rename domain to aggregate_type (everywhere)
* **kernel:** use aggregate_id instead of stream_id
* **kernel:** rename command key() to target() for clarity
* **kernel:** refine command, event and snapshot keys
* **kernel:** route all commands through a singleton aggregate manager
* **kernel:** remove manager behaviour (used for routing)
* **kernel:** remove lifecycle management from kernel layer
* **kernel:** turn the kernel into a plain OTP app

### Features

* **contract:** add contain/2 to the range ADT ([0f3eb9e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0f3eb9eb9f3f2103118ded83aff8cd10574a90f6))
* **contract:** add difference/2 to the range ADT ([cadf54a](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cadf54afa427e6004dc28e6201964f55c22c9ce8))
* **contract:** add equal/2 to the range ADT ([4a85896](https://github.com/ccamel/erlang-event-sourcing-xp/commit/4a85896a230aea7581a53226410af5a3e9f34dae))
* **contract:** add intersection/2 to the range ADT ([31fb6c8](https://github.com/ccamel/erlang-event-sourcing-xp/commit/31fb6c8d8143c989500d748c9d685bbf09024a83))
* **contract:** add lt/2 to the range ADT ([439d82d](https://github.com/ccamel/erlang-event-sourcing-xp/commit/439d82d42b5d97008563fc941dbc3505df4475cd))
* **contract:** add overlap/2 to the range ADT ([5542f1f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5542f1f1bb8fb78026346dd6f051d2301193f9e9))
* **contract:** add projection checkpoint store behavior ([61c3bc7](https://github.com/ccamel/erlang-event-sourcing-xp/commit/61c3bc71ba4b2aa01673789b934601f884c522b5))
* **core:** refine store startup and validation ([5ed9e55](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5ed9e553e67cb86c91646b53513c6ca84be52555))
* **example:** extract interactive bank account example into standalone script ([5ea9e33](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5ea9e333b006e8f97260293cba4ad69890ea5937))
* **kernel:** add projection event log folding ([7bb5ce7](https://github.com/ccamel/erlang-event-sourcing-xp/commit/7bb5ce77b9fa7da0443df893f8c007b0618f182e))
* **kernel:** add projection runtime ([9ee6ddd](https://github.com/ccamel/erlang-event-sourcing-xp/commit/9ee6ddd31d2edfe023a703512afedddaf1de82d5))
* **kernel:** handle aggregate process failures in command dispatch ([f9c8691](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f9c8691480d47159881789a2cc12f394c9541883))
* **kernel:** introduce registry mapping aggregate_type to aggregate_module ([0e2acc9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0e2acc980f173bb19549d71f9f7d5f089b217c36))
* **kernel:** make snapshot interval configurable ([d4b0f57](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d4b0f57028c9482d01a5756ca1966a93492de498))
* **projection:** add managed projection runners ([1ccc6ae](https://github.com/ccamel/erlang-event-sourcing-xp/commit/1ccc6ae5a0624e7cf0faea7e445d20e8622539d9))
* **store_ets:** add global event positions ([b397992](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b397992be87205d8e3555c6441ad460db337665d))
* **store_file:** add File store backend ([e16058b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e16058b69f7c2766ccd5a4447f4a5ffbf772b52e))
* **store_file:** add global event index ([19f5d73](https://github.com/ccamel/erlang-event-sourcing-xp/commit/19f5d73063373a59395975cc8fac82ee385afc16))
* **store_mnesia:** add global event positions ([0c09f08](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0c09f080286e5945f70df07f24b191feb18ec4e8))
* **xp:** improve xp (demo) application ([32f777d](https://github.com/ccamel/erlang-event-sourcing-xp/commit/32f777d54449ab08c3cee868a7c3352596ea36bc))
* **xp:** wire projection runtime into demo app ([8c829cc](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8c829cc962e3f9b13bfbce93aaf269bbc2f16c7f))


### Bug Fixes

* **contract:** correct behavior of advance/2 to return empty range when beyond upper bound ([4f7f60a](https://github.com/ccamel/erlang-event-sourcing-xp/commit/4f7f60ab2daa05a812fe0182094bb479614c0708))
* **contract:** correct error tuple for invalid range creation ([dff2608](https://github.com/ccamel/erlang-event-sourcing-xp/commit/dff260845da1298e1b294771c7d813d0397c5dc1))
* **file:** handle file:write_file error return type ([1c6b31e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/1c6b31e9009233619b27a698e3dcd93cfd84f4fc))
* **kernel:** add (missing) event_type/1 callback to aggregate behavior ([97ec156](https://github.com/ccamel/erlang-event-sourcing-xp/commit/97ec156891c10299635c953139f694450d8b2948))
* **kernel:** add warning log for missing registry entry in init/1 ([c67b810](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c67b810cdea4d78071b0eac7c25d13523437e6a5))
* **kernel:** align manager dispatch specs with actual return types ([95774e9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/95774e9cf44c78d87d5c82093ae9ed3ffcb8b2fb))
* **kernel:** make checkpoint ets startup race-safe ([1c5e5db](https://github.com/ccamel/erlang-event-sourcing-xp/commit/1c5e5dbcad6e6687b4818e2ef85996f0ff7d6e7e))
* **kernel:** preserve event order in aggregate batches ([59046e4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/59046e437240da1f53df3681acb12237d9c06076))
* **xp:** enforce positive withdraw amounts ([813f7da](https://github.com/ccamel/erlang-event-sourcing-xp/commit/813f7da84908a50e818bf185d4bfbf97871f7570))


### Documentation

* **kernel:** document projection runner failure mode ([7e768e4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/7e768e49672dfc3e3c5b68a69760b3b50d4d40d7))
* **kernel:** tighten aggregate process documentation ([ff3cea9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/ff3cea91f66786b7f62809bba67b5d2170bf96d4))
* **README:** add codecov badge ([c1aa4e3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c1aa4e327d8f6fce6d29623711d0c5e34c5c4ab2))
* **README:** add pull-based projection runtime and checkpointing details ([2dde721](https://github.com/ccamel/erlang-event-sourcing-xp/commit/2dde721ece56fd484e348bd9acee59ce736fc752))
* **README:** clarify command payload and aggregate type resolution ([19af86b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/19af86b5792b4ce6067a1000f9ae48bee73b158b))
* **README:** describe file store backend (+ cosmetics) ([dd9174a](https://github.com/ccamel/erlang-event-sourcing-xp/commit/dd9174acd2d617924e1c9dff5aa3333d1a6b07af))
* **README:** describe lint workflow (dialyzer, fmt) ([9663a18](https://github.com/ccamel/erlang-event-sourcing-xp/commit/9663a189851092c79393015837326cf8066f41fc))
* **README:** document global event folding ([fa2f543](https://github.com/ccamel/erlang-event-sourcing-xp/commit/fa2f54371e1d5e8384db5622d3461a2db6ee9e62))
* **README:** document kernel refactor and supervision tree ([fdd21b4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/fdd21b4515616aaf28c629510694dee059170409))
* **README:** document managed projections ([8cfdf16](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8cfdf169befe4ceb6b7bcd6fbdfe93fa1c401fad))
* **README:** document projection app runtime ([6a4de80](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6a4de80d85feabea0849a239f5755c3e70bb4984))
* **README:** include capabilities for each store ([29bfe3c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/29bfe3ca4192b21f963310a0a119bed42a0994cc))
* **README:** refresh feature overview ([1eee3a9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/1eee3a9f13fa75a635290c4b281ed7dc4e4c660a))
* **README:** specify event store backend roadmap ([e91c279](https://github.com/ccamel/erlang-event-sourcing-xp/commit/e91c279bba4344c2962a461f055123df8f17ecbd))


### Styles

* **contract:** polish style ([14990a8](https://github.com/ccamel/erlang-event-sourcing-xp/commit/14990a88d4c01a7905028448e27fbbbc97d6a1c5))
* fix line length lint ([8ee4e12](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8ee4e123fbc9afdc8deec120fb9968f27c33a58e))
* **kernel:** make linter happy again ([7f509bb](https://github.com/ccamel/erlang-event-sourcing-xp/commit/7f509bb96b7dc7a93cebda0ee719b7f854776183))
* **kernel:** simplify metadata and tags handling ([0214388](https://github.com/ccamel/erlang-event-sourcing-xp/commit/02143885ccc5d566f2440e9fda049793b7eef5ac))


### Refactors

* apply es_ prefix to all modules (simplify naming) ([8ceee1e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8ceee1ed9e694c2bbd70eed4a391172b62657cc3))
* **contract:** change fold callback to use interval as first-class parameter ([6a020f2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6a020f274da01609250cea2651a85b4bda4248b3))
* **contract:** rename interval ADT into range ([c6c3056](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c6c30561867a752a5023217f9be03e18e0c48b54))
* **core:** split store behaviours ([a6022c2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a6022c2043b40f4787a3d8b81fa06123488b1558))
* extract event sourcing contract into dedicated app ([33241ee](https://github.com/ccamel/erlang-event-sourcing-xp/commit/33241eea41191e684fc1481c7ab13266896ec5c8))
* **kernel:** change event store behavior to return result tuples ([8186b17](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8186b170878ca5ae3480abfb16e9a8e3f228ddf1))
* **kernel:** configure store via OTP application environment ([6fb6c45](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6fb6c45811d557a9908f34f6c225d44686a8a7ef))
* **kernel:** extract rehydration logic from aggregate init ([60c7c70](https://github.com/ccamel/erlang-event-sourcing-xp/commit/60c7c70d60ea779091f64040d24ed6abbf0dd8b4))
* **kernel:** migrate es_kernel_aggregate_sup to modern dynamic supervisor ([f2001cf](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f2001cf13deae1f518ecc6c707dd743e8a788da6))
* **kernel:** refine command, event and snapshot keys ([8ad27c2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8ad27c25444c7d7970363ce9e9f324703149d879))
* **kernel:** remove lifecycle management from kernel layer ([07ddecb](https://github.com/ccamel/erlang-event-sourcing-xp/commit/07ddecbf8c1e13b63d0b225871295f68e9c34a5c))
* **kernel:** remove manager behaviour (used for routing) ([acb0e75](https://github.com/ccamel/erlang-event-sourcing-xp/commit/acb0e75950264e7192b42c4faa8edb141c142da5))
* **kernel:** remove wrapper functions from es_kernel_store ([d835daf](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d835daf926f1b985c8f37fabe4e508a97ef8529c))
* **kernel:** rename command key() to target() for clarity ([58d60e9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/58d60e9be95bdad5a90c6036ae13545f775aeba9))
* **kernel:** rename dispatch to execute in es_kernel_aggregate ([cb49631](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cb49631f5eabf4a55a4d32f35cd338d1055fa154))
* **kernel:** rename domain to aggregate_type (everywhere) ([4188fc1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/4188fc1a346046cf4532c872402624a990d0607e))
* **kernel:** restructure stream_id as {domain, aggregate_id} tuple ([b475ab7](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b475ab7c92596ba6fc80fd4c8742bf6e44ed4013))
* **kernel:** route all commands through a singleton aggregate manager ([ed6c697](https://github.com/ccamel/erlang-event-sourcing-xp/commit/ed6c6972e88e18226ae58ce7c1965fea02f00adc))
* **kernel:** turn the kernel into a plain OTP app ([b7af467](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b7af467b32193ebc6b391ede4fee314f51f44268))
* **kernel:** use aggregate_id instead of stream_id ([eade7e5](https://github.com/ccamel/erlang-event-sourcing-xp/commit/eade7e5c0afde8e4dd70467b3888d3e4d33f0004))
* merge es_contract into es_kernel application ([f23018a](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f23018a7859e94c00e0fee051cac2bf306c889b3))
* move contract types to dedicated modules ([6c9bd74](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6c9bd74907577b10e1b4c64ed5d06cf17985c561))
* **projection:** move projection runtime to dedicated app ([93a5f07](https://github.com/ccamel/erlang-event-sourcing-xp/commit/93a5f0752eb3fcea59fbe073b23170a5eb0d3113))
* **range:** normalize/relax range creation logic ([8cac1d9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8cac1d95c664b8183c702950a354576ea8b816ae))
* remove configurable sequence_zero and sequence_next functions ([055087e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/055087eddb2013e011e5f3e127e382f2886b7ea3))
* rename es_core to es_kernel ([d7fd4c1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d7fd4c1765ecf0755f182dc6b2a82f005a62b976))
* rename event store and snapshot store callbacks ([74a5dc4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/74a5dc4d9a7550c278ce5a19094a981665ce8194))
* reorder fold/4 callback parameters ([39d927e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/39d927e4344e96f76aea475fadbcbee101e8dc00))
* split store backends into dedicated apps ([fa9dd51](https://github.com/ccamel/erlang-event-sourcing-xp/commit/fa9dd51f4a2ef831e79f4cbc342c861cc2867143))
* **store_ets:** make store_es a standalone OTP application ([73f716d](https://github.com/ccamel/erlang-event-sourcing-xp/commit/73f716d72569e7e41e8f4c3d86584cbb83dcdf84))
* **store_ets:** parametrize table name with configurable defaults ([d66b918](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d66b918f5b479b91c13ac71fe8409e3cfd0b0221))
* **store_mnesia:** make store_es a standalone OTP application ([d37902e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d37902e549f46447776744d2a113da724f39c913))
* **store_mnesia:** parametrize table name with configurable defaults ([de2300e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/de2300e133e2217bcd7b7db09b90b33410b428d1))
* **store:** clarify meaning of store context ([844e054](https://github.com/ccamel/erlang-event-sourcing-xp/commit/844e0543a32cd566e7deba766f845fc04cf14c34))
* **store:** split event and snapshot stores ([bcb6199](https://github.com/ccamel/erlang-event-sourcing-xp/commit/bcb619914c22f780f77961cd7481171b015b78f0))


### Performance Improvements

* **kernel:** optimize retrieve_events to build event lists in O(n) ([889be9e](https://github.com/ccamel/erlang-event-sourcing-xp/commit/889be9e974818d76f63e410a291f92aa996ad24d))


### Tests

* **contract:** add comprehensive unit tests for event_sourcing_interval module ([012d846](https://github.com/ccamel/erlang-event-sourcing-xp/commit/012d8465ebcf6197c6ee891b9597e28f955a86b3))
* **contract:** cover contain/2 for the range ADT ([f9839c1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f9839c17a299b8f8886e0c7dcc2281a0044ad439))
* **contract:** cover difference/2 for the range ADT ([90a7533](https://github.com/ccamel/erlang-event-sourcing-xp/commit/90a75337a7ad4fb0eb0661397e0ef8498a0722b9))
* **contract:** cover equal/2 for the range ADT ([b6072e1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b6072e1dc668ee412561add6759a7faefbd37b5a))
* **contract:** cover intersection/2 for the range ADT ([a7d047b](https://github.com/ccamel/erlang-event-sourcing-xp/commit/a7d047b7a4f7dcdb02675e042045d7764358bf59))
* **contract:** cover lt/2 for the range ADT ([b73e816](https://github.com/ccamel/erlang-event-sourcing-xp/commit/b73e8164babf39a61c9b19c3c65219296b9d85cf))
* **contract:** cover overlap/2 for the range ADT ([2fd9119](https://github.com/ccamel/erlang-event-sourcing-xp/commit/2fd91194ad4f978ccbefcb12178fa79bfde2cf1b))
* **contract:** make range tests black-box ([f994fa5](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f994fa5c877e5e7ee8217562e5500950dc4165ea))
* **kernel:** add aggregate_survives_dead_worker test case ([cb450e0](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cb450e0402a5b5e3a9f00afe85a3272038bc23af))
* **kernel:** cover file store backend ([0236ec9](https://github.com/ccamel/erlang-event-sourcing-xp/commit/0236ec9360822aafcde0dc4b0a3f5c21769fc657))
* **kernel:** cover global event folding ([1e65094](https://github.com/ccamel/erlang-event-sourcing-xp/commit/1e65094f6528f468a73547282dda7f921115d9bc))
* **kernel:** cover projection runtime ([5d779e3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/5d779e30f78eccf897ce04d3c25afc8ab9c5967f))
* **projection:** cover projection management ([79830cd](https://github.com/ccamel/erlang-event-sourcing-xp/commit/79830cdd89d28b7032778ff9939293965edf4032))
* **projection:** ensure polling runner cleanup ([f5e6a33](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f5e6a33d723c0a6de747d556211010d2dc126165))
* remove domain from aggregateId (not necessary) ([ced40f8](https://github.com/ccamel/erlang-event-sourcing-xp/commit/ced40f8822e7b4568a7bd15a5d7ca6c8d2dffd59))
* **xp:** put bank_account_aggregate under testing ([21f5df0](https://github.com/ccamel/erlang-event-sourcing-xp/commit/21f5df005eacbb7bc391999f7b469bb03da54b79))


### Build System

* **agents:** bring erlang_otp_developer to life ([43d6fc1](https://github.com/ccamel/erlang-event-sourcing-xp/commit/43d6fc10103c3f9e6f08dc45e45c027911b9827f))
* **agents:** remove unnecessary tools field ([61731ec](https://github.com/ccamel/erlang-event-sourcing-xp/commit/61731ec3a808c7643c24b755618a9c162ad05bc7))
* **deps:** bump actions/cache from 4 to 5 ([2db2fc8](https://github.com/ccamel/erlang-event-sourcing-xp/commit/2db2fc816a1cba666ef3b177213f864c793d01d8))
* **deps:** bump actions/checkout from 5 to 6 ([beed6fc](https://github.com/ccamel/erlang-event-sourcing-xp/commit/beed6fc9c1a4d634de13fe411b53c72e2a416f12))
* **deps:** bump codecov/codecov-action from 5 to 6 ([4a3c7a4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/4a3c7a40f9212d0cfaf697734c21a702f90a577d))
* **deps:** bump crazy-max/ghaction-import-gpg from 6 to 7 ([8522c7c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8522c7c3fba4582f184436d4c90ac7051f9a89fb))
* **project:** configure covertool coverdata properly ([809ce64](https://github.com/ccamel/erlang-event-sourcing-xp/commit/809ce64499b6ea660e7de757fb697b7c7b916f65))
* **rebar:** add projection app to umbrella ([25fce84](https://github.com/ccamel/erlang-event-sourcing-xp/commit/25fce844dd785a857cf702d058c5bd21306e5e9f))
* **release:** add escript to generate release BOM ([dcaf2f4](https://github.com/ccamel/erlang-event-sourcing-xp/commit/dcaf2f469d155badc9c48be423477841074f7f29))
* **release:** categorize non-feature commits in changelog ([ec7d421](https://github.com/ccamel/erlang-event-sourcing-xp/commit/ec7d421d7f4aa0cc09dc3476ce72846338cfafbf))


### Continuous Integration

* **codecov:** ignore demo app coverage ([4a597e2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/4a597e2044d9c1c637cbc1409645206190020c91))
* **workflow:** addcoverage reporting job and upload to Codecov ([22c0631](https://github.com/ccamel/erlang-event-sourcing-xp/commit/22c0631427d7181575a68ead7a3c241cc002d828))
* **workflow:** ensure injected demo snippet is up to date ([884609c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/884609ca856e7487a059624308fc67da15792caf))
* **workflow:** fix example script path ([deea666](https://github.com/ccamel/erlang-event-sourcing-xp/commit/deea666c78308a6fb034be670db7300c9ac90efe))


### Chores

* **project:** add data directory to git ignore list ([9cdf6a3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/9cdf6a3d7f0f8937b462cc88604a7b88e87fb4e5))

## [1.1.0](https://github.com/ccamel/erlang-event-sourcing-xp/compare/v1.0.0...v1.1.0) (2025-10-25)


### Features

* **core:** add ETS-based snapshot storage ([c0813df](https://github.com/ccamel/erlang-event-sourcing-xp/commit/c0813df48998cd95cb4b300f45d26232a4b44dd0))
* **core:** add Mnesia-based snapshot storage ([3917490](https://github.com/ccamel/erlang-event-sourcing-xp/commit/3917490ba1da4ef3986638c89f4c4a134c6e2e87))
* **core:** introduce snapshot mechanism ([cefcfb6](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cefcfb6969d2fa9afd488f1a55ed09a03ccfee98))

## 1.0.0 (2025-04-02)


### Features

* **core:** add core_mgr_aggregate implementation ([d901a2f](https://github.com/ccamel/erlang-event-sourcing-xp/commit/d901a2fdf91995f00ba2cf9f89979b723f1fff27))
* **core:** add dispatch/1 to aggregate to entirely hide gen_server ([f3a39cc](https://github.com/ccamel/erlang-event-sourcing-xp/commit/f3a39ccd6bbec7417ffb1f8ca32ebaefe514fb55))
* **core:** add ETS event store ([8f08219](https://github.com/ccamel/erlang-event-sourcing-xp/commit/8f08219bfe17cc085740bd67296ad2748161648f))
* **core:** add gen_server aggregate behaviour for event-sourced domain logic ([59593d3](https://github.com/ccamel/erlang-event-sourcing-xp/commit/59593d37a6fad65e3aaff6a66be25deca0f64b41))
* **core:** add limit option to event retrieval function ([cd27ea7](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cd27ea7b741f3f42af3cf7b92fd8fb3bf38fc44d))
* **core:** handle conflicts and enfore atomicity in Mnesia persistence ([cfd16de](https://github.com/ccamel/erlang-event-sourcing-xp/commit/cfd16de7089031ba1705aa762a5d67d4f648bac1))
* **core:** improve mnesia storage management ([11985ab](https://github.com/ccamel/erlang-event-sourcing-xp/commit/11985ab67a0f339cb3e2a08a581a5584de07e263))
* **core:** introduce configurable sequence and timestamp options ([0598490](https://github.com/ccamel/erlang-event-sourcing-xp/commit/05984908be363e09b36b1c29adab90289f8d2fd6))
* **core:** introduce routing behaviour module ([090bec2](https://github.com/ccamel/erlang-event-sourcing-xp/commit/090bec2fd923e6abd39728fb42ccd6b9426fd3b3))
* **core:** log persisted events ([00ffe97](https://github.com/ccamel/erlang-event-sourcing-xp/commit/00ffe970feac627916edc099266004ddf02b8009))
* **core:** switch to persist_events for event stream batch persistence ([6373e32](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6373e32468996ddc03b436ce008cf7b098baa25c))
* **core:** use cursor based limit queries for mnesia ([af36aa8](https://github.com/ccamel/erlang-event-sourcing-xp/commit/af36aa80ed065aaf79a55f51841de2266d53c060))
* **lib:** implement persist_event/3 and retrieve_and_fold_events/4 ([bc42558](https://github.com/ccamel/erlang-event-sourcing-xp/commit/bc42558529603da409c68d974e58e60bbea04aeb))
* **lib:** scaffold event_sourcing_core lib ([47edf82](https://github.com/ccamel/erlang-event-sourcing-xp/commit/47edf8262e0afaa18a0beaa8e06a6e3e1b956361))
* **store:** add helper function to easily retrieve events ([15c0c73](https://github.com/ccamel/erlang-event-sourcing-xp/commit/15c0c735e9fd682fa3bec8977ea910101c40014e))


### Bug Fixes

* **core:** perform batch insert of events in ETS backend ([6314d7c](https://github.com/ccamel/erlang-event-sourcing-xp/commit/6314d7cd01fdc7d07b36548a61137d4fed1abaaa))
