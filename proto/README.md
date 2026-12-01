# Invoker control schemas

`control.proto` mirrors `proto/podtest/invoker/v1/control.proto` in Podtest at
the exact commit in `control.podtest-sha`. Make changes in Podtest first and
update the copy and pin together. The build generates protobuf-c bindings only
from `control.proto`; no generated C files are checked in.

`control-v2-proposal.proto` is a review draft, not a wire contract or generation input.
