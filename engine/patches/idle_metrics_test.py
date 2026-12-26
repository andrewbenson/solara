import os
import unittest
from pathlib import Path


class IdleMetrics(unittest.TestCase):
    def source(self, path, feature):
        text = " ".join((Path(os.environ["CHROMIUM_SRC"]) / path).read_text().split())
        self.assertIn(f"BASE_FEATURE(kSolara{feature}, base::FEATURE_DISABLED_BY_DEFAULT);", text)
        return text

    def test_page_metrics(self):
        text = self.source("chrome/browser/performance_manager/chrome_browser_main_extra_parts_performance_manager.cc",
                           "PageResourceMetrics")
        self.assertIn("if (!BUILDFLAG(IS_MAC) || base::FeatureList::IsEnabled(kSolaraPageResourceMetrics)) { "
                      "graph->PassToGraph( std::make_unique<performance_manager::metrics::PageResourceMonitor>()); }", text)
        self.assertEqual(text.count("metrics::PageResourceMonitor>"), 1)
        self.assertIn("UserPerformanceTuningNotifier>", text)

    def test_idle_observer(self):
        text = self.source("chrome/browser/user_education/user_education_service_factory.cc", "EducationIdlePolling")
        self.assertIn("BuildServiceInstanceForBrowserContextImpl( context, disable_idle_polling_ || "
                      "(BUILDFLAG(IS_MAC) && !base::FeatureList::IsEnabled(kSolaraEducationIdlePolling)))", text)
        self.assertIn("disable_idle_polling ? std::make_unique<StubIdleObserver>() : CreatePollingIdleObserver()", text)

    def test_renderer_metrics(self):
        text = self.source("third_party/blink/renderer/controller/blink_initializer.cc", "RendererPeakMemory")
        self.assertIn("if (!BUILDFLAG(IS_MAC) || base::FeatureList::IsEnabled(kSolaraRendererPeakMemory)) { "
                      "HighestPmfReporter::Initialize(main_thread_task_runner); }", text)
        self.assertEqual(text.count("HighestPmfReporter::Initialize("), 1)
        self.assertIn("MemorySaverController::Initialize();", text)
        self.assertIn("CrashMemoryMetricsReporterImpl::Instance();", text)

    def test_benchmark(self):
        text = self.source("chrome/browser/metrics/chrome_browser_main_extra_parts_metrics.cc", "TpmBenchmark")
        self.assertIn("if ((!BUILDFLAG(IS_MAC) || base::FeatureList::IsEnabled(kSolaraTpmBenchmark)) && "
                      "base::ShouldRecordSubsampledMetric( GetTpmMetricsSamplingProbability(chrome::GetChannel()))) { "
                      "base::ThreadPool::PostDelayedTask(", text)
        self.assertEqual(text.count("&crypto::MaybeMeasureTpmOperations"), 1)


if __name__ == "__main__":
    unittest.main()
