# Rollback rehearsal 1: a "bad release" that crashes at startup in web mode only.
# migrate/period-end still work, so the upgrade passes its hooks and fails at rollout, like a real bad build.
# Built on demand with az acr build; never deployed outside a rehearsal.
ARG BASE
FROM ${BASE}
ENTRYPOINT ["sh", "-c", "if [ \"$1\" = web ]; then echo 'rehearsal: bad build, exiting' >&2; exit 1; fi; exec dotnet MiniErp.Api.dll \"$@\"", "--"]