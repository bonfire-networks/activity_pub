defmodule ActivityPub.DocTest do
  use ExUnit.Case

  doctest ActivityPub.Federator.Worker.ReceiverRouter
  doctest ActivityPub.Federator.Workers.PublisherWorker

  doctest ActivityPub.Utils,
    only: [ascii_host: 1, safe_percent_decode: 1, text_only: 1, to_datetime: 1]

  doctest ActivityPub.Object.MergePatch, import: true
  # the ex_confusables fork's own suite doesn't run in the umbrella
  doctest ExConfusables, only: [normalize: 1]
end
