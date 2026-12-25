"""Negative controls for the live experiment's evidence. No network operations."""
from collections import Counter
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
from live import check_evidence, scoped_exit_matches, snapshot
import profile as acceptance
from runtime import node_evidence, tcp_evidence


class Evidence(unittest.TestCase):
    def test_scoped_session_requires_both_views_and_original_listener(self):
        route = b"destination: default\ninterface: utun9\nflags: <UP,STATIC,IFSCOPE>\n"
        with patch.object(acceptance, "system_listener", return_value="original") as owner, \
                patch.object(acceptance, "snapshot", return_value=((), ())) as paths, \
                patch.object(acceptance, "run", return_value=route) as lookup:
            def verify():
                acceptance.verify_scoped("utun9", ((), ()), ((), ()), "original")

            verify()
            self.assertEqual([call.args[-1] for call in lookup.call_args_list],
                             ["100.64.0.1", "198.51.100.13"])
            for wrong in (route.replace(b"IFSCOPE", b"GATEWAY"), route.replace(b"utun9", b"en0"),
                          route.replace(b"UP,", b"UP,BLACKHOLE,"), route.replace(b"default", b"198.51.100.12")):
                lookup.side_effect = [route, wrong]
                with self.assertRaises(RuntimeError):
                    verify()
            lookup.side_effect = None
            paths.return_value = "changed"
            with self.assertRaises(RuntimeError):
                verify()
            paths.return_value = ((), ())
            owner.return_value = "replacement"
            with self.assertRaises(RuntimeError):
                verify()

    def test_tcp_binding_requires_all_control_and_node_sockets(self):
        rows = [b"7443 0\n", b"7443 4\n", b"1080 4\n", b"1080 4\n"]
        valid = b"".join(rows)
        self.assertTrue(tcp_evidence(valid, 4, 9))
        self.assertFalse(tcp_evidence(valid, 4, 4))
        self.assertFalse(tcp_evidence(valid, 0, 9))
        self.assertFalse(tcp_evidence(valid + rows[-1], 4, 9))
        for i, row in enumerate(rows):
            for wrong in (b"", b"443 4\n", row[:5] + b"9\n",
                          row[:5] + (b"4\n" if i == 0 else b"0\n")):
                changed = rows.copy()
                changed[i] = wrong
                self.assertFalse(tcp_evidence(b"".join(changed), 4, 9))

    def test_selected_node_requires_matching_port_and_all_retries(self):
        proof = b"7443 0\n7443 4\n1080 4\n1080 4\n"
        attempt = b"53001 4\n"
        self.assertTrue(node_evidence(proof + attempt * 2, proof, 53001, 4))
        for data in (proof, attempt, proof + b"7443 4\n", proof + attempt + b"53001 0\n",
                     proof + b"53001 9\n" + attempt, proof + attempt[:-1]):
            self.assertFalse(node_evidence(data, proof, 53001, 4))

    def test_scoped_exit_retains_gateway_and_interface(self):
        original = (b"destination: default", b"mask: default", b"gateway: 192.0.2.1", b"interface: en0")
        clone = (b"destination: 192.0.2.12", *original[2:], b"flags: <UP,GATEWAY,HOST,WASCLONED,IFSCOPE>")
        self.assertTrue(scoped_exit_matches(original, original))
        self.assertTrue(scoped_exit_matches(original, clone))
        for field, replacement in ((1, b"gateway: 192.0.2.2"), (2, b"interface: utun1"),
                                   (3, b"flags: <UP,GATEWAY,HOST,IFSCOPE>"),
                                   (3, b"flags: <UP,GATEWAY,HOST,WASCLONED>"),
                                   (3, clone[3][:-1] + b",BLACKHOLE>"),
                                   (3, clone[3][:-1] + b",STATIC>")):
            changed = list(clone)
            changed[field] = replacement
            self.assertFalse(scoped_exit_matches(original, changed))

    def test_only_live_scoped_snapshot_accepts_original_exit_clone(self):
        original = (b"destination: default", b"mask: default", b"gateway: 192.0.2.1", b"interface: en0")
        clone = (b"destination: 192.0.2.12", *original[2:], b"flags: <UP,GATEWAY,HOST,WASCLONED,IFSCOPE>")
        def read(*args):
            if args[-1] == "192.0.2.12":
                return b"\n".join(clone)
            if args[0] == "/usr/sbin/netstat":
                return b"192.0.2.12 192.0.2.1 UGHWI en0"
            return b"\n".join(original)

        with patch("live.run", side_effect=read):
            self.assertEqual(snapshot(cache_baseline=original)[0], original)
            with self.assertRaises(RuntimeError):
                snapshot()
            clone = (clone[0], b"gateway: 192.0.2.2", *clone[2:])
            with self.assertRaises(RuntimeError):
                snapshot(cache_baseline=original)

    def test_silence_and_partial_matches_are_not_rejection(self):
        for lines in ([], [b"matched TCP REJECT"], [b"matched TCP LAB", b"matched UDP LAB"],
                      [b"matched TCP REJECT", b"matched UDP REJECT", b"unexpected selection"]):
            with self.assertRaises(RuntimeError):
                check_evidence(lines, "REJECT", Counter())

    def test_proxy_contact_invalidates_rejection(self):
        with self.assertRaises(RuntimeError):
            check_evidence([b"matched TCP REJECT", b"matched UDP REJECT"], "REJECT", Counter(control=1))

    def test_missing_datagram_invalidates_allow(self):
        with self.assertRaises(RuntimeError):
            check_evidence([b"matched TCP LAB", b"matched UDP LAB"], "LAB",
                           Counter(control=2, tcp=1, tcp_bytes=16384, udp=1))


if __name__ == "__main__":
    unittest.main(verbosity=2)
