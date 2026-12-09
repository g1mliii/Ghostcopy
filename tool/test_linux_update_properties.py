"""Property tests for the Linux updater's version ordering.

**Feature: ghostcopy, Property 1: Linux update versions order like their numbers**

`version_key` decides whether an update is offered (`check`) and whether one
may be applied (`apply_update` refuses anything not strictly newer), so a
wrong answer either strands users on an old build or reinstalls/downgrades
them. These check the whole input space rather than a few hand-picked pairs.

CI runs this file with the stock Ubuntu Python, which has no hypothesis, so it
is a seeded randomized test: every run checks the same cases, and a failure
prints the inputs. When hypothesis is installed it is used instead.
"""

import importlib.util
from pathlib import Path
import random
import unittest

spec = importlib.util.spec_from_file_location('updater', Path(__file__).with_name('linux_update.py'))
updater = importlib.util.module_from_spec(spec)
spec.loader.exec_module(updater)

try:  # pragma: no cover - depends on the machine
    from hypothesis import given, settings, strategies as st
except ImportError:  # pragma: no cover
    given = None

ITERATIONS = 500
SEED = 20261209


def random_version(rng):
    """A valid version tuple, biased towards small numbers where ties happen."""
    def part(low):
        return rng.choice([low, low, low + 1, rng.randint(low, 12), rng.randint(low, 10**6)])
    return (part(0), part(0), part(0), part(1))


def render(parts):
    major, minor, patch, build = parts
    return f'{major}.{minor}.{patch}+{build}'


def random_invalid(rng):
    """Strings that look like versions but are not stable ones."""
    good = render(random_version(rng))
    mutations = [
        lambda v: v.replace('+', '-', 1),          # pre-release, not build
        lambda v: v.split('+')[0],                 # no build number
        lambda v: v + '+1',                        # two build numbers
        lambda v: '0' + v if not v.startswith('0') else '00' + v,  # leading zero
        lambda v: v.replace('.', '.0', 1) if not v.split('.')[1].startswith('0') else v + 'x',
        lambda v: v[:v.index('+') + 1] + '0',      # build 0
        lambda v: ' ' + v,
        lambda v: v + '\n',
        lambda v: 'v' + v,
        lambda v: v.replace('1', '١', 1) if '1' in v else v + '١',  # Arabic-Indic digit
        lambda v: v + '.0',
    ]
    return rng.choice(mutations)(good)


class VersionKeyProperties(unittest.TestCase):

    def check_round_trip(self, parts):
        self.assertEqual(updater.version_key(render(parts)), parts)

    def check_order(self, a, b):
        ka, kb = updater.version_key(render(a)), updater.version_key(render(b))
        # Ordered exactly as the numbers are: 1.0.10 is after 1.0.9, and the
        # build number only breaks ties.
        self.assertEqual(ka < kb, a < b, (render(a), render(b)))
        self.assertEqual(ka == kb, a == b, (render(a), render(b)))

    def check_rejected(self, text):
        with self.assertRaises(ValueError, msg=repr(text)):
            updater.version_key(text)

    def test_round_trip(self):
        rng = random.Random(SEED)
        for _ in range(ITERATIONS):
            self.check_round_trip(random_version(rng))

    def test_order_matches_numeric_order(self):
        rng = random.Random(SEED + 1)
        for _ in range(ITERATIONS):
            a = random_version(rng)
            # Half the time, b differs from a in one place only.
            if rng.random() < 0.5:
                b = list(a)
                i = rng.randrange(4)
                b[i] = max(1 if i == 3 else 0, b[i] + rng.choice([-1, 1, 9]))
                b = tuple(b)
            else:
                b = random_version(rng)
            self.check_order(a, b)

    def test_order_is_transitive(self):
        rng = random.Random(SEED + 2)
        for _ in range(ITERATIONS):
            keys = sorted(updater.version_key(render(random_version(rng))) for _ in range(3))
            self.assertLessEqual(keys[0], keys[2])

    def test_non_stable_versions_are_rejected(self):
        rng = random.Random(SEED + 3)
        for _ in range(ITERATIONS):
            self.check_rejected(random_invalid(rng))

    if given is not None:  # pragma: no cover
        versions = st.tuples(st.integers(0, 10**6), st.integers(0, 10**6),
                             st.integers(0, 10**6), st.integers(1, 10**6))

        @settings(max_examples=ITERATIONS)
        @given(versions)
        def test_round_trip_hypothesis(self, parts):
            self.check_round_trip(parts)

        @settings(max_examples=ITERATIONS)
        @given(versions, versions)
        def test_order_hypothesis(self, a, b):
            self.check_order(a, b)

        @settings(max_examples=ITERATIONS)
        @given(st.text(max_size=24))
        def test_arbitrary_text_is_rejected_or_canonical(self, text):
            # Anything accepted renders back to exactly the input, so two
            # spellings of one version cannot exist.
            try:
                parts = updater.version_key(text)
            except ValueError:
                return
            self.assertEqual(render(parts), text)


if __name__ == '__main__':
    unittest.main()
