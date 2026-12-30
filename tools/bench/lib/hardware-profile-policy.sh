#!/usr/bin/env bash
# hardware-profile-policy.sh — per-profile claim-scope ceiling and topology registry.
#
# Source this file; it defines functions only and has no side effects.
#
# Profiles are described in docs/hardware-profiles.md. This library holds the
# machine-checkable rules that follow from a profile id:
#
#   1. Direct-run claim scope. Under a profile with execution_class exploratory, a
#      direct single-target run and a baseline are never comparison-eligible,
#      whatever the contract says. The one exception is not decided here: the
#      kernel-version axis campaign can mark a leg step comparison_eligible
#      (tools/bench/lib/axis-exploratory.sh).
#   2. Cross-runtime comparisons. Under such a profile no pair of runtimes is
#      compared at all.
#   3. Topology. A topology id states how the three roles (system under test,
#      database, load generator) are placed and linked. Ids follow
#      <host-scope>-<link>; each profile admits a fixed set of them.
#
# Functions:
#   hardware_profile_claim_scope_ceiling <profile>
#       Prints "exploratory" for a profile whose direct runs are exploratory,
#       nothing otherwise.
#   assert_cross_runtime_comparison_allowed_for_profile <profile>
#       Returns 0 when pairs of runtimes may be compared under the profile.
#       Otherwise prints the refusal and its reason on stderr and returns 1.
#   assert_cross_runtime_diagnostic_allowed_for_profile <profile> <mode>
#       Two runtimes may be observed under such a profile only by a script that names
#       a registered diagnostic mode. The output is no comparison: no result.json,
#       claim-status non_eligible, stored under results/diagnostic/.
#   assert_claim_scope_allowed_for_profile <profile> <claim_scope>
#       Returns 0 when the scope is allowed. Otherwise prints the refusal and its
#       reason on stderr and returns 1. Accepts both CLI spelling
#       (comparison-eligible) and artifact spelling (comparison_eligible).
#   hardware_topology_ids
#       Prints every registered topology id, one per line.
#   hardware_profile_allowed_topologies <profile>
#       Prints the topology ids the profile admits, one per line.
#   hardware_profile_requires_topology <profile>
#       Returns 0 when a run under the profile must state its topology.
#   assert_topology_allowed_for_profile <profile> <topology>
#       Returns 0 when the pair is consistent (an empty topology is consistent
#       for every profile that does not require one). Otherwise prints the
#       reason on stderr and returns 1.
#   hardware_profile_required_hypervisor <profile>
#       Prints the hypervisor vendor a capture under the profile must report
#       (guest profiles), nothing otherwise.
#   hardware_profile_requires_host_facts <profile>
#       Returns 0 when a capture under the profile must embed operator-supplied
#       hypervisor-host facts.

if [[ -n "${_HARDWARE_PROFILE_POLICY_SH_LOADED:-}" ]]; then
  return 0
fi
_HARDWARE_PROFILE_POLICY_SH_LOADED=1

# Registered topology ids.
#   single-box-loopback    all roles in one OS instance, loopback between them
#   single-host-vm-bridge  one guest per role on one hypervisor host, virtual
#                          NICs on one software bridge
#   three-host-lan-1g      one guest per role on three physical hosts, joined by
#                          1 Gbit/s Ethernet on the bridge the guests use
#   single-guest-loopback  all roles in one KVM guest, loopback between them, each
#                          guest CPU pinned to one host CPU
readonly HARDWARE_TOPOLOGY_SINGLE_BOX_LOOPBACK="single-box-loopback"
readonly HARDWARE_TOPOLOGY_SINGLE_HOST_VM_BRIDGE="single-host-vm-bridge"
readonly HARDWARE_TOPOLOGY_THREE_HOST_LAN_1G="three-host-lan-1g"
readonly HARDWARE_TOPOLOGY_SINGLE_GUEST_LOOPBACK="single-guest-loopback"

readonly HARDWARE_PROFILE_LAB_PVE_VM_AMD64="lab-pve-vm-amd64"

hardware_topology_ids() {
  printf '%s\n' \
    "$HARDWARE_TOPOLOGY_SINGLE_BOX_LOOPBACK" \
    "$HARDWARE_TOPOLOGY_SINGLE_HOST_VM_BRIDGE" \
    "$HARDWARE_TOPOLOGY_THREE_HOST_LAN_1G" \
    "$HARDWARE_TOPOLOGY_SINGLE_GUEST_LOOPBACK"
}

hardware_profile_claim_scope_ceiling() {
  local profile="${1:-}"
  case "$profile" in
    "$HARDWARE_PROFILE_LAB_PVE_VM_AMD64") printf 'exploratory\n' ;;
    *) ;;
  esac
}

# The shared-hardware facts behind both refusals, in one sentence.
_hardware_profile_claim_scope_ceiling_reason() {
  local profile="${1:-}"
  case "$profile" in
    "$HARDWARE_PROFILE_LAB_PVE_VM_AMD64")
      printf '%s\n' "KVM guests on a shared laboratory hypervisor host: other guests may run on the host, the guest sees no SMT topology, and hypervisor settings are recorded but not controlled"
      ;;
    *) ;;
  esac
}

assert_claim_scope_allowed_for_profile() {
  local profile="${1:-}"
  local claim_scope="${2:-}"
  local ceiling=""

  ceiling="$(hardware_profile_claim_scope_ceiling "$profile")"
  [[ -n "$ceiling" ]] || return 0

  case "$claim_scope" in
    comparison-eligible|comparison_eligible)
      echo "ERROR: claim scope '${claim_scope}' is refused under hardware profile '${profile}' for a direct run or a baseline: a single trial is not a comparison, and this profile seeds no baseline and no cross-runtime claim." >&2
      echo "       Reason: $(_hardware_profile_claim_scope_ceiling_reason "$profile")." >&2
      echo "       Use --claim-scope ${ceiling}. Only a kernel-version axis leg step can be comparison_eligible here. See docs/hardware-profiles.md -> ${profile}." >&2
      return 1
      ;;
    *)
      return 0
      ;;
  esac
}

assert_cross_runtime_comparison_allowed_for_profile() {
  local profile="${1:-}"

  [[ -n "$(hardware_profile_claim_scope_ceiling "$profile")" ]] || return 0
  echo "ERROR: cross-runtime comparisons are refused under hardware profile '${profile}': no Exeris-vs-other-runtime claim may be produced on shared laboratory hardware." >&2
  echo "       Reason: $(_hardware_profile_claim_scope_ceiling_reason "$profile")." >&2
  echo "       See docs/hardware-profiles.md -> ${profile}." >&2
  return 1
}

assert_cross_runtime_diagnostic_allowed_for_profile() {
  local profile="${1:-}" mode="${2:-}"
  case "$mode" in
    transport-cost) return 0 ;;
  esac
  assert_cross_runtime_comparison_allowed_for_profile "$profile" || true
  echo "ERROR: '${mode}' is not a registered diagnostic mode (registered: transport-cost)." >&2
  return 1
}

hardware_profile_allowed_topologies() {
  local profile="${1:-}"
  case "$profile" in
    "$HARDWARE_PROFILE_LAB_PVE_VM_AMD64")
      printf '%s\n' "$HARDWARE_TOPOLOGY_SINGLE_HOST_VM_BRIDGE" "$HARDWARE_TOPOLOGY_THREE_HOST_LAN_1G" \
        "$HARDWARE_TOPOLOGY_SINGLE_GUEST_LOOPBACK"
      ;;
    *)
      printf '%s\n' "$HARDWARE_TOPOLOGY_SINGLE_BOX_LOOPBACK"
      ;;
  esac
}

hardware_profile_requires_topology() {
  local profile="${1:-}"
  [[ "$profile" == "$HARDWARE_PROFILE_LAB_PVE_VM_AMD64" ]]
}

# Guest profiles: the hypervisor the guest must report, and whether the capture
# must embed operator-supplied hypervisor-host facts.
hardware_profile_required_hypervisor() {
  local profile="${1:-}"
  case "$profile" in
    "$HARDWARE_PROFILE_LAB_PVE_VM_AMD64") printf 'kvm\n' ;;
    *) ;;
  esac
}

hardware_profile_requires_host_facts() {
  local profile="${1:-}"
  [[ "$profile" == "$HARDWARE_PROFILE_LAB_PVE_VM_AMD64" ]]
}

assert_topology_allowed_for_profile() {
  local profile="${1:-}"
  local topology="${2:-}"
  local allowed=""
  local candidate=""

  allowed="$(hardware_profile_allowed_topologies "$profile" | paste -sd' ' -)"

  if [[ -z "$topology" ]]; then
    if hardware_profile_requires_topology "$profile"; then
      echo "ERROR: hardware profile '${profile}' requires an explicit topology (allowed: ${allowed})." >&2
      echo "       Pass --topology <id> to capture-env.sh or export BENCH_TOPOLOGY=<id>." >&2
      return 1
    fi
    return 0
  fi

  for candidate in $allowed; do
    [[ "$candidate" == "$topology" ]] && return 0
  done

  echo "ERROR: topology '${topology}' is not valid for hardware profile '${profile}' (allowed: ${allowed})." >&2
  echo "       Registered topology ids: $(hardware_topology_ids | paste -sd' ' -). See docs/hardware-profiles.md -> Topology ids." >&2
  return 1
}
