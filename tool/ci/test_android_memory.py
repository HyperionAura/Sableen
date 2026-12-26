import unittest
from unittest.mock import Mock

if __package__:
    from .android_memory import memory_kib, sample, video_decoders
else:
    from android_memory import memory_kib, sample, video_decoders


MEMORY = '''
** MEMINFO in pid 32348 [com.blue.sableen] **
  Native Heap    80520    80492
         Native Heap:    80492                          84380
            Graphics:    54683                          54683
           TOTAL PSS:   243835            TOTAL RSS:   428803       TOTAL SWAP PSS:       15
'''
CLIENT = '''
      Client:
        Name: c2.qti.hevc.decoder
        Config: 540 x 960,  MaxInputSize=8847360,  NumInputSlots=10,  NumOutputSlots=18
        Resources:
non-secure-codec/hw-video-codec:[]:1
battery/hw-video-codec:[]:1
'''
ACTIVE = f'Processes:\n  Pid: 32348\n{CLIENT}'
HISTORY = f'Process Pid override:\nEvent logs:\n  Pid: 32348\n{CLIENT}'


class AndroidMemoryTest(unittest.TestCase):
    def test_reports_pss_summary_and_only_live_video_decoders_for_the_process(self):
        other = 'Pid: 323480\n' + CLIENT
        audio = CLIENT.replace('video-codec', 'audio-codec').replace('hevc', 'aac')
        encoder = CLIENT.replace('decoder', 'encoder')
        report = ACTIVE + audio + encoder + other + HISTORY
        shell = Mock(side_effect=[MEMORY, report, '32348\n'])
        self.assertEqual(sample(shell, '32348'), [243835, 80492, 54683, 1, 'c2.qti.hevc.decoder@540x960'])
        self.assertEqual(video_decoders('Processes:\n' + other + HISTORY, '32348'), [])

    def test_counts_simultaneous_decoders_without_deduplicating_names(self):
        self.assertEqual(len(video_decoders(ACTIVE + CLIENT + HISTORY, '32348')), 2)

    def test_missing_metrics_do_not_look_like_resource_release(self):
        for report in ('Permission Denial', ACTIVE, HISTORY):
            with self.subTest(report=report), self.assertRaises(ValueError):
                video_decoders(report, '32348')
        with self.assertRaises(ValueError):
            memory_kib(MEMORY.replace('Graphics:', ''), '32348')

    def test_rejects_a_process_restart_before_or_during_collection(self):
        with self.assertRaises(ValueError):
            memory_kib(MEMORY, '32349')
        with self.assertRaises(ValueError):
            sample(Mock(side_effect=[MEMORY, ACTIVE + HISTORY, '32349']), '32348')
