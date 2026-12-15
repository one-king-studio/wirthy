-- post_json.lua — make `wrk` send a POST with a JSON body.
--
-- wrk only does GET by default, and `ab` cannot POST a body cleanly, so the
-- /json row needs a script. Without this the REST endpoint could not be
-- benchmarked with the same instrument as every other row - and a row measured
-- by a different client is not comparable.

wrk.method = "POST"
wrk.headers["Content-Type"] = "application/json"
wrk.body = '{"hello":"world","n":42}'
