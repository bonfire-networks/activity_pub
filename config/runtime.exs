import Config

# Env vars read when the app starts, over the defaults in `activity_pub.exs`. Each sets its key only when it is set. An app that uses this library reads them in its own runtime config (Bonfire: `Bonfire.Federate.ActivityPub.RuntimeConfig`).

# a delivery with no signature of any kind, which its origin does not serve either, is accepted with ACCEPT_UNSIGNED_ACTIVITIES=1
if System.get_env("ACCEPT_UNSIGNED_ACTIVITIES") == "1" do
  config :activity_pub, :incoming_signatures, unsigned: :accept
end

# Linked Data signatures (`RsaSignature2017`) in incoming documents are checked with VERIFY_LD_SIGNATURES=1, else handled as absent (see `ActivityPub.Safety.LinkedDataSignatures.enabled?/0`)
if System.get_env("VERIFY_LD_SIGNATURES") == "1" do
  config :activity_pub, :incoming_signatures, ld_signatures: :verify
end
