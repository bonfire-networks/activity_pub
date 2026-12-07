import Config

config :activity_pub,
  env: config_env(),
  # FEP-844e: capabilities advertised via actor generator.implements
  implements: [
    %{"href" => "https://www.w3.org/TR/activitypub/"},
    %{"href" => "https://datatracker.ietf.org/doc/html/rfc9421"},
    %{"href" => "https://w3id.org/fep/8b32"}
  ],
  # sign what we send with an HTTP signature:
  sign_object_fetches: true,
  # refuse to serve our objects to a fetch that is not signed (Mastodon's "authorized fetch"): `false`, `true` (all but the documents of public actors, so servers that don't sign their fetches can still find them) or `:all` (see `ActivityPub.Config.signed_fetch_required/0`)
  reject_unsigned: false,
  # FEP-8b32: sign what we send with an Object Integrity Proof (made by a key derived from the actor's RSA key)
  sign_object_integrity_proofs: true,
  object_integrity_cryptosuite: "eddsa-jcs-2022",
  # how a proof's `domain` is checked: `:relay` accepts our own host, or the group relaying the activity (FEP-1b12); see `ActivityPub.Safety.IntegrityProofs`
  object_integrity_domain_check: :relay,
  # HTTP signature algorithms: changes to the built-in order (ML-DSA-44, ML-DSA-65, ML-DSA-87, RSA, Ed25519), which a new release may add to. Outgoing RFC 9421 requests are signed with the first one a host is known to verify; every host verifies RSA, so nothing after it is used (Ed25519 is accepted but not signed with). An actor's ML-DSA key is made at the first ML-DSA level (65 and 87 make a `Signature` header of 4.4 and 6.2 KB, over Cowboy's default 4096-byte limit for one header value)
  http_signature_algs: [
    # moved ahead of the built-in order, in this order, eg. ["ed25519"] to sign with Ed25519 to hosts that verify it
    prefer: [],
    # never signed with, and refused when verifying, eg. an algorithm an advisory discourages (RSA stays the last resort to sign with, as some hosts verify nothing else)
    disabled: [],
    # what an admin UI may call each algorithm; one a release adds to the built-in order needs one here
    labels: %{
      "ml-dsa-44" => "ML-DSA-44 (post-quantum, accepted most widely)",
      "ml-dsa-65" => "ML-DSA-65 (post-quantum, stronger, larger requests)",
      "ml-dsa-87" =>
        "ML-DSA-87 (post-quantum, strongest, largest requests, refused by some servers)",
      "rsa-v1_5-sha256" => "RSA (most widely supported)",
      "ed25519" => "Ed25519 (elliptic curve, fast)"
    }
  ],
  # the edit history Pleroma and Akkoma federate inside an edited object (`formerRepresentations`, its earlier versions): dropped on receipt unless `true`, since nothing here reads it and its origin still has it
  keep_received_edit_history: false,
  # how far a delivery is trusted by what signed it (see `ActivityPub.Safety`); a signature we cannot check counts as none
  incoming_signatures: [
    # no signature of any kind, and its origin does not serve it: `:reject` or `:accept` (also ACCEPT_UNSIGNED_ACTIVITIES=1, see `runtime.exs`)
    unsigned: :reject,
    # a signature that does not hold and nothing else vouches for it, and its origin does not serve it: `:reject` or `:accept`
    invalid: :reject,
    # one signature holds and another does not: a valid HTTP signature (always the author's own server's), but the proof or LD signature in the body does not hold: `:accept` (on the HTTP signature), `:refetch` (the origin's copy instead) or `:reject`
    partly_invalid: :accept
    # an activity relayed to us (FEP-1b12): `relayed: :trust` the relayed copy, or `:verify` it by refetching from its origin. Left unset here so an older `relayed_activity_trust` setting still counts; `:trust` when neither is set
  ],
  # Known software that validates RFC 9421 signatures, with minimum version (:any = all versions).
  # Used by nodeinfo-based format inference in Instances.maybe_infer_format_from_software/2.
  rfc9421_software: %{
    "mastodon" => "4.5.0",
    "hollo" => :any,
    "mitra" => :any,
    "fedify" => "1.6.0"
  },
  # MLS-over-ActivityPub: types counted as MLS-related for the actor's `mls:messages` collection.
  # `object_types` are matched against an inbox activity's wrapped object type (application messages are
  # a PrivateMessage/PublicMessage object wrapped in a Create); `activity_types` against the activity's
  # own top-level type (for any MLS types delivered as bare activities). Extend per deployment.
  mls_message_object_types: ["PrivateMessage", "PublicMessage", "Welcome", "GroupInfo"],
  mls_message_activity_types: []

# adapter: MyApp.Adapter,
# repo: MyApp.Repo

# config :nodeinfo, :adapter, MyApp.NodeinfoAdapter

config :activity_pub, :instance,
  hostname: "localhost",
  local_login_redirect_uri: "/login?go=",
  federation_publisher_modules: [ActivityPub.Federator.APPublisher],
  federation_reachability_timeout_days: 7,
  # Max. depth of reply-to and reply activities fetching on incoming federation, to prevent out-of-memory situations while fetching very long threads.
  federation_incoming_max_recursion: 10,
  handle_unknown_activities: true

# rewrite_policy: [MyApp.MRF]

# Objects nested in the fields of another object (an event's `location`) are stored as objects of their own, and the field keeps their id (`ActivityPub.Federator.NestedObjects`). Which fields hold objects is read from the document's `@context`: the terms it defines as IRIs, plus `include_fields`, minus `exclude_fields` (the same names as the options of one call to `NestedObjects.ingest/2`, which are added to these and win over them).
config :activity_pub, :nested_objects,
  # what is done with a nested object nobody vouched for (its own proof, or the document carrying it authenticated as its owner or by its origin), unless `include_fields` says otherwise for the field (`{field, policy}`): `:authenticate_or_store` (store it as `unverified`), `:authenticate_or_drop`, `:authenticate_or_fetch_or_store` or `:authenticate_or_fetch_or_drop`. Not fetching by default, which would slow each delivery and load other servers: whoever reads an `unverified` one can fetch it
  default_policy: :authenticate_or_store,
  # terms to ingest that no context defines as an IRI, as names, or as `{name, policy}` to set what is done with an object in that field
  include_fields: [],
  # object-valued in the vocabulary, but not ours to ingest: they name who or what a document is about or addressed to, media and tags (handled by their own extensions), and the pages, endpoints and links around a collection
  # exclude_fields: [], # see defaults in `ActivityPub.Federator.NestedObjects.Terms`
  # how many remote contexts one document may make us fetch (the sender chooses the URLs)
  max_remote_contexts: 5

config :activity_pub, :boundaries,
  block: [],
  silence_them: [],
  ghost_them: []

config :activity_pub, :mrf_simple,
  reject: [],
  accept: [],
  media_removal: [],
  media_nsfw: [],
  report_removal: [],
  avatar_removal: [],
  banner_removal: []

config :http_signatures, adapter: ActivityPub.Safety.HTTP.Signatures

config :activity_pub, :http,
  proxy_url: nil,
  user_agent: "ActivityPub federation library",
  send_user_agent: true,
  adapter: [
    recv_timeout: 30_000,
    connect_timeout: 10_000
  ]

config :activity_pub, ActivityPub.Web.Endpoint,
  render_errors: [
    view: ActivityPub.Web.ErrorView,
    accepts: ~w(json),
    layout: false
  ]

config :activity_pub,
  json_contexts: %{
    "Accept" => %{
      "QuoteRequest" => "https://w3id.org/fep/044f#QuoteRequest"
    },
    "QuoteRequest" => %{
      "QuoteRequest" => "https://w3id.org/fep/044f#QuoteRequest",
      "quote" => %{
        "@id" => "https://w3id.org/fep/044f#quote",
        "@type" => "@id"
      }
    },
    "QuoteAuthorization" => %{
      "QuoteAuthorization" => "https://w3id.org/fep/044f#QuoteAuthorization",
      "gts" => "https://gotosocial.org/ns#",
      "interactingObject" => %{
        "@id" => "gts:interactingObject",
        "@type" => "@id"
      },
      "interactionTarget" => %{
        "@id" => "gts:interactionTarget",
        "@type" => "@id"
      }
    },
    actor: %{
      # TODO: expose Aliases in these fields
      "movedTo" => "as:movedTo",
      "alsoKnownAs" => %{
        "@id" => "as:alsoKnownAs",
        "@type" => "@id"
      },
      "sensitive" => "as:sensitive",
      # TODO
      "manuallyApprovesFollowers" => "as:manuallyApprovesFollowers",
      # FEP-844e: capability discovery:
      "implements" => %{
        "@id" => "https://w3id.org/fep/844e#implements",
        "@type" => "@id",
        "@container" => "@set"
      },
      # MLS-over-ActivityPub (https://swicg.github.io/activitypub-e2ee/): the `mls` prefix, the actor's
      # keyPackages collection, and the `mls:messages` collection (received MLS activities, so E2EE
      # clients can skip scanning the inbox — https://purl.archive.org/socialweb/mls#messages)
      "mls" => "https://purl.archive.org/socialweb/mls#",
      "keyPackages" => %{
        "@id" => "https://purl.archive.org/socialweb/mls#keyPackages",
        "@type" => "@id"
      },
      "mls:messages" => %{
        "@id" => "https://purl.archive.org/socialweb/mls#messages",
        "@type" => "@id"
      },
      # Mastodon-compatible featured collection (pinned posts)
      "featured" => %{
        "@id" => "http://joinmastodon.org/ns#featured",
        "@type" => "@id"
      }
    },
    object: %{
      "Hashtag" => "as:Hashtag",
      "sensitive" => "as:sensitive",
      # "conversation": "ostatus:conversation", # TODO?
      "ValueFlows" => "https://w3id.org/valueflows#",
      "om2" => "http://www.ontology-of-units-of-measure.org/resource/om-2/",
      "quote" => %{
        "@id" => "https://w3id.org/fep/044f#quote",
        "@type" => "@id"
      },
      "_misskey_quote" => "https://misskey-hub.net/ns/#_misskey_quote",
      "quoteAuthorization" => %{
        "@id" => "https://w3id.org/fep/044f#quoteAuthorization",
        "@type" => "@id"
      },
      "pt" => "https://joinpeertube.org/ns#",
      # the size in bytes of an attachment's file, as PeerTube sends it
      "size" => %{
        "@id" => "pt:size",
        "@type" => "http://schema.org/Number"
      },
      # MLS-over-ActivityPub: KeyPackage object type and endorsement fields
      "KeyPackage" => "https://purl.archive.org/socialweb/mls#KeyPackage",
      "mlsSignature" => "https://purl.archive.org/socialweb/mls#Signature",
      "mlsSignerKeyId" => "https://purl.archive.org/socialweb/mls#SignerKeyId"
    }
  }

config :hammer,
  backend: {Hammer.Backend.ETS, [expiry_ms: 60_000 * 60 * 4, cleanup_interval_ms: 60_000 * 10]}
