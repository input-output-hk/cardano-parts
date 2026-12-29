# Read the same network definitions as the Just recipes, including outside the devShell.
const project = path self ../..
export def cardano-network [
  name: string
  --extras  # Include downstream governance networks from EXTRA_ENV_MAGIC.
  --optional  # Permit an unlisted local network for delegation queries.
]: nothing -> record {
  let defaults = if ($env.CARDANO_ENV_DEFAULTS? | is-empty) {
    ^nix eval --json $"($project)#cardano-parts.lib.environmentDefaults" | from json
  } else {
    $env.CARDANO_ENV_DEFAULTS | from json
  }
  let extra = $env.EXTRA_ENV_MAGIC? | default "" | str trim
  let overrides = if $extras and ($extra | is-not-empty) {
    $extra | from json
  } else { {} }
  let networks = $defaults | columns | append ($overrides | columns) | uniq
  if $name not-in $networks {
    if $optional { return {} }
    error make --unspanned {
      msg: $"Unknown environment '($name)'. Supported: ($networks | str join ', ')"
    }
  }
  # Downstream-only networks default to the NG CLI. A magic override for
  # an existing network keeps its tool defaults.
  let cfg = $defaults | get -o $name | default {UNSTABLE: true}
  let magic = $overrides | get -o $name | default $cfg.magic?
  if $magic == null {
    error make --unspanned {
      msg: $"Missing network magic for ($name). Update cardano-parts and reload the devShell."
    }
  }
  $cfg | upsert magic ($magic | into string)
}
