#!/bin/sh
# `jdtls` on PATH: the Eclipse JDT language server's own launcher, started with the platform's Maven
# settings as m2e's global settings whenever the container carries its credential (qits-2962).
#
# WHY. jdt.ls resolves a project's dependencies through its embedded m2e, which is not the `mvn`
# launcher: it never reads MAVEN_ARGS, so the `-s /etc/qits/maven-settings-token.xml` that
# /etc/profile.d/qits-workspace.sh puts there for `mvn` and `./mvnw` never reached it. With no
# settings it dialled the `qits-maven` repository and Maven Central with no credential, both
# answered 401, and every import, type and diagnostic that depended on a dependency was wrong.
#
# WHY THIS ROUTE AND NO OTHER. Measured against the shipped jdt.ls 1.64 / m2e 2.8:
#
#   * m2e has no ${maven.conf} default. Its global settings come only from its preference
#     `eclipse.m2.globalSettingsFile`, so a `conf/settings.xml` anywhere in the image is never read.
#     (Nor is there a system Maven to give one: every repository builds through `./mvnw`.)
#   * Its user settings default to ${user.home}/.m2/settings.xml, and user.home is HOME, which is
#     /workspace in a project agent container: never written (the checkout follower's never-write
#     rule), and /claude-home elsewhere, a volume every container on the estate shares.
#   * jdt.ls copies `java.configuration.maven.globalSettings`/`userSettings` into m2e's INSTANCE
#     preferences only when the client sends them. The jdtls-lsp plugin sends none, and the client
#     is not ours to configure.
#
# A value in m2e's DEFAULT preference scope, read from -Declipse.pluginCustomization at startup,
# sits under all of that: jdt.ls's preference updates only ever touch the instance scope, so the
# default survives them, while a client that does send a setting still wins, and a user
# ~/.m2/settings.xml still layers over these global ones, exactly as it would over `mvn`'s.
#
# INERT WITHOUT A CREDENTIAL, the profile's rule for `mvn`: both hosts answer 401 anonymously, so
# without QITS_TOKEN nothing is added and m2e stays on stock Maven Central. The settings file sends
# QITS_TOKEN as a bearer header and nothing else.
#
# A caller that passes its own pluginCustomization keeps it: Equinox reads only one.
#
# NODE ROUTING (qits-3004) NEEDS NOTHING HERE. The settings file this launcher points m2e at
# reads ${env.QITS_MAVEN_REPOSITORY_URL} / ${env.QITS_MAVEN_CENTRAL_URL} — the same two names
# qits-workspace-profile.sh exports, already overridden there from a node-routed lease's
# /run/qits-node/artifacts.env when it applies. jdt.ls, like this launcher, runs as a descendant of
# the login shell the workspace daemon starts every command in (`bash -lc`), so it inherits
# whichever value the profile exported — there is no second place that URL is computed, and no
# second file to teach about the node mirror.

JDTLS=/opt/jdtls/bin/jdtls
CUSTOMIZATION=/etc/qits/jdtls-plugin-customization.ini

if [ -n "${QITS_TOKEN:-}" ]; then
  case " $* " in
    *eclipse.pluginCustomization=*) ;;
    *) exec "$JDTLS" "--jvm-arg=-Declipse.pluginCustomization=$CUSTOMIZATION" "$@" ;;
  esac
fi
exec "$JDTLS" "$@"
