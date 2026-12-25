#!/usr/bin/env python3
"""Project general configuration from a primary home into a secondary account home.

Never edits a primary file. Credentials are never copied: Claude and Codex use explicit allowlists,
Grok (whose upstream policy shares its whole config files) uses a recursive credential-key denylist.

  project-settings.py <provider> <primary> <target>            create or update inherited entries
  project-settings.py --refresh <provider> <primary> <target>  re-sync projected keys; keys the
      account wrote itself (sign-in state, trust prompts) are preserved; previous file -> .previous
"""
import hashlib
import json
import os
from copy import deepcopy
from pathlib import Path
import re
import sys
import tempfile
import tomllib

CLAUDE_KEYS = {'mcpServers', 'projects', 'theme', 'hasCompletedOnboarding', 'lastOnboardingVersion', 'editorMode'}
SETTINGS_KEYS = {'permissions', 'hooks', 'enabledPlugins', 'extraKnownMarketplaces', 'statusLine', 'language',
                 'model', 'outputStyle', 'includeCoAuthoredBy', 'alwaysThinkingEnabled', 'spinnerTipsEnabled'}
CODEX_KEYS = {'model', 'model_reasoning_effort', 'model_verbosity', 'approval_policy', 'sandbox_mode', 'sandbox_workspace_write',
              'mcp_servers', 'features', 'projects', 'plugins', 'hooks', 'tui', 'notice', 'history', 'shell_environment_policy',
              'agents', 'personality', 'web_search', 'file_opener', 'analytics', 'feedback',
              # Credential-storage preference only (file/keyring/auto); Codex namespaces the keyring by CODEX_HOME.
              'cli_auth_credentials_store'}
SECRET_KEY = re.compile(r'(api[_-]?key|token|secret|password|passwd|credential|auth|cookie|session[_-]?key|bearer)', re.I)


def without_secrets(value):
    if isinstance(value, dict):
        return {k: without_secrets(v) for k, v in value.items() if not SECRET_KEY.search(str(k))}
    if isinstance(value, list):
        return [without_secrets(v) for v in value]
    return value


def toml_key(key):
    return key if re.fullmatch(r'[A-Za-z0-9_-]+', key) else json.dumps(key, ensure_ascii=False)


def toml_value(value):
    if isinstance(value, bool): return str(value).lower()
    if isinstance(value, (int, float)): return str(value)
    if isinstance(value, str): return json.dumps(value, ensure_ascii=False)
    if isinstance(value, list): return '[' + ', '.join(toml_value(v) for v in value) + ']'
    if isinstance(value, dict): return '{ ' + ', '.join(toml_key(k) + ' = ' + toml_value(v) for k, v in value.items()) + ' }'
    raise ValueError('Unsupported configuration value')


def dump_toml(obj):
    return ''.join(toml_key(k) + ' = ' + toml_value(v) + '\n' for k, v in obj.items())


def atomic_write(path, text, refresh):
    if refresh and path.exists():
        atomic_write(path.with_name(path.name + '.previous'), path.read_text(), False)
    fd, temp = tempfile.mkstemp(dir=path.parent, prefix='.' + path.name)
    with os.fdopen(fd, 'w') as handle:
        handle.write(text)
    os.chmod(temp, 0o600)
    os.replace(temp, path)


INHERITED = {
    '.claude.json': ('mcpServers',),
    'settings.json': ('hooks', 'enabledPlugins', 'extraKnownMarketplaces'),
    'config.toml': ('mcp_servers', 'hooks', 'plugins'),
}


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def inherited(obj, dest):
    return {group: {name: fingerprint(value) for name, value in obj[group].items()}
            for group in INHERITED[dest.name] if isinstance(obj.get(group), dict)}


def reconcile(current, previous, projected, dest):
    # A locally changed or removed entry belongs to the account. Only touch
    # entries that still match the last projection, or newly introduced names.
    merged = deepcopy(current)
    for group in INHERITED[dest.name]:
        old = previous.get(group, {})
        new = projected.get(group, {})
        local = merged.get(group, {})
        if not all(isinstance(x, dict) for x in (old, new, local)):
            continue
        for name in old.keys() | new.keys():
            if name in old:
                if name not in local or fingerprint(local[name]) != old[name]:
                    continue
            elif name in local:
                continue
            if name in new:
                local[name] = new[name]
            else:
                local.pop(name, None)
        if local:
            merged[group] = local
        elif old:
            merged.pop(group, None)
    return merged


def project(source, dest, load, dump, select, refresh, preserve=None, follow=True):
    marker = dest.with_name('.agentdeck-inherit-' + dest.name)
    if not source.is_file() or dest.is_symlink() or marker.is_symlink():
        return
    automatic = dest.exists() and not refresh
    if automatic and (not follow or not marker.is_file()):
        return
    stamp = source.stat().st_mtime_ns
    if automatic:
        previous = json.loads(marker.read_text())
        if previous['mtime'] == stamp:
            return
    projected = select(load(source.read_text()))
    result = projected
    if dest.exists():
        original = dest.read_text()
        current = load(original)
        if automatic:
            result = reconcile(current, previous['groups'], projected, dest)
        else:
            keys = projected.keys() | select(current).keys()
            result = {k: v for k, v in current.items() if k not in keys}
            result.update(deepcopy(projected))
        if preserve is not None:
            preserve(current, result)
        if result != current:
            text = dump(result)
            if dest.is_symlink() or dest.read_text() != original:
                raise ValueError('Account settings changed during sync')
            atomic_write(dest, text, refresh)
    else:
        atomic_write(dest, dump(result), False)
    if follow:
        state = {'mtime': stamp, 'groups': inherited(projected, dest)}
        atomic_write(marker, json.dumps(state), False)


def codex_settings(config, primary):
    projected = {key: value for key, value in config.items() if key in CODEX_KEYS}
    if 'hooks' in projected:
        projected['hooks'] = {key: value for key, value in projected['hooks'].items() if key != 'state'}
    if 'mcp_servers' in projected:
        projected['mcp_servers'] = deepcopy(projected['mcp_servers'])
    for server in projected.get('mcp_servers', {}).values():
        env = server.get('env', {})
        if env.get('CODEX_HOME') == str(primary):
            del env['CODEX_HOME']
            if not env:
                del server['env']
            env_vars = server.setdefault('env_vars', [])
            if 'CODEX_HOME' not in env_vars:
                env_vars.append('CODEX_HOME')
    return projected


def preserve_codex_hook_state(current, projected):
    hooks = current.get('hooks', {})
    if 'state' in hooks:
        projected.setdefault('hooks', {})['state'] = hooks['state']


def shared_codex_hook_keys(primary, target):
    source = primary / 'hooks.json'
    link = target / 'hooks.json'
    if not link.is_symlink() or not source.is_file():
        return []
    try:
        if not link.samefile(source):
            return []
        hooks = json.loads(source.read_text()).get('hooks', {})
    except (OSError, ValueError, AttributeError):
        return []  # Codex reports errors in user-authored hook files.
    keys = []
    for event, groups in hooks.items() if isinstance(hooks, dict) else ():
        if not isinstance(groups, list):
            continue
        event_key = re.sub(r'(?<!^)(?=[A-Z])', '_', event).lower()
        for group_index, group in enumerate(groups):
            handlers = group.get('hooks') if isinstance(group, dict) else None
            if isinstance(handlers, list):
                keys.extend(f'{source}:{event_key}:{group_index}:{index}' for index in range(len(handlers)))
    return keys


def codex_servers(directory):
    try:
        return tomllib.loads((directory / 'config.toml').read_text()).get('mcp_servers', {})
    except (OSError, ValueError):
        return {}  # Leave configuration diagnostics to Codex.


def codex_launch_overrides(primary, target):
    settings = {}
    duplicate = shared_codex_hook_keys(primary, target)
    if duplicate:
        # Codex can load ~/.codex/hooks.json as project hooks under the home directory.
        # Suppress those keys only; the secondary account's user hooks have separate keys.
        settings['hooks.state'] = dict.fromkeys(duplicate, {'enabled': False})
    primary_servers = codex_servers(primary)
    home_overrides = {}
    for name, server in codex_servers(target).items():
        if not isinstance(server, dict) or 'command' not in server:
            continue
        selected_home = server.get('env', {}).get('CODEX_HOME')
        primary_home = primary_servers.get(name, {}).get('env', {}).get('CODEX_HOME')
        if selected_home == str(primary) or (selected_home is None and primary_home == str(primary)):
            home_overrides[name] = {'env': {'CODEX_HOME': str(target)}}
    if home_overrides:
        settings['mcp_servers'] = home_overrides
    return [f'{key} = {toml_value(value)}' for key, value in settings.items()]


def main():
    args = sys.argv[1:]
    if args[:1] == ['--codex-launch-overrides']:
        primary, target = map(Path, args[1:])
        print(json.dumps(codex_launch_overrides(primary, target)))
        return
    refresh = bool(args) and args[0] == '--refresh'
    if refresh: args = args[1:]
    provider, primary_arg, target_arg = args
    primary, target = Path(primary_arg), Path(target_arg)
    if primary.resolve() == target.resolve(): raise ValueError('Refusing to change the primary home')
    target.mkdir(parents=True, exist_ok=True, mode=0o700)
    load_json = json.loads
    dump_json = lambda obj: json.dumps(obj, indent=2) + '\n'
    if provider == 'claude':
        source = primary / '.claude.json'
        if primary.resolve() == (Path.home() / '.claude').resolve(): source = Path.home() / '.claude.json'
        project(source, target / '.claude.json', load_json, dump_json, lambda o: {k: v for k, v in o.items() if k in CLAUDE_KEYS}, refresh)
        project(primary / 'settings.json', target / 'settings.json', load_json, dump_json, lambda o: {k: v for k, v in o.items() if k in SETTINGS_KEYS}, refresh)
    elif provider == 'codex':
        project(primary / 'config.toml', target / 'config.toml', tomllib.loads, dump_toml,
                lambda config: codex_settings(config, primary), refresh, preserve_codex_hook_state)
    elif provider == 'grok':
        project(primary / 'config.toml', target / 'config.toml', tomllib.loads, dump_toml, without_secrets, refresh, follow=False)
        project(primary / 'settings.json', target / 'settings.json', load_json, dump_json, without_secrets, refresh, follow=False)
    else:
        raise ValueError('Unsupported provider')


if __name__ == '__main__':
    main()
