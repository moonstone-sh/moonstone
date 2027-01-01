"""Argument boundaries through the public moon run command on each native host."""


def verify(moon, project):
    probe = project / 'argument probe.lua'
    probe.write_text('-- argument boundaries inspected by the native fixture runtime\n')
    values = ['', 'two words', 'a&b', 'x|y', '%PATH%', '$HOME', 'a!b', 'a^b', 'quote"inside', 'end\\', 'café λ']
    output = moon('run', probe.name, '--', *values, cwd=project)
    actual = [bytes.fromhex(line[4:]).decode('utf-8') for line in output.splitlines() if line.startswith('arg:')]
    assert actual == values, output
    moon('run', probe.name, '--', 'fail', cwd=project, failure=True, expected_exit=17)
    moon('run', 'legacy', cwd=project, failure=True)
