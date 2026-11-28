import unittest

class RequiredCheckCanary(unittest.TestCase):
    def test_canary(self):
        self.assertEqual(len(['fixture']), 1)
