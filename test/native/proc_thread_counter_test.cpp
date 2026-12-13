#include "proc_thread_counter.h"

#include <cassert>
#include <cstdint>
#include <cstdlib>
#include <iostream>
#include <limits>
#include <string>
#include <utility>
#include <vector>

namespace {

std::string make_stat_line(const std::string& comm, const std::string& user,
                           const std::string& system,
                           const std::string& start) {
  std::string line = "123 (" + comm + ") S";
  for (int field = 4; field <= 22; ++field) {
    line += " ";
    line += field == 14 ? user : field == 15 ? system : field == 22 ? start : "0";
  }
  return line + " 4096 100\n";
}

void expect_counter(const std::string& input, uint64_t start, uint64_t ticks) {
  ThreadCpuCounter actual{7, 11};
  assert(parse_thread_cpu_counter(input.c_str(), actual));
  assert(actual.start == start);
  assert(actual.ticks == ticks);
}

void expect_rejected_without_mutation(const std::string& label,
                                      const std::string& input,
                                      ThreadCpuCounter& output) {
  const ThreadCpuCounter before = output;
  if (parse_thread_cpu_counter(input.c_str(), output)) {
    std::cerr << "unexpectedly parsed invalid /proc stat case: " << label << '\n';
    std::abort();
  }
  assert(output.start == before.start);
  assert(output.ticks == before.ticks);
}

void expect_schedstat(const std::string& input, uint64_t tick_hz,
                      uint64_t expected_ticks) {
  uint64_t ticks = 7;
  assert(parse_thread_schedstat(input.c_str(), tick_hz, ticks));
  assert(ticks == expected_ticks);
}

void expect_rejected_schedstat(const std::string& label,
                               const std::string& input,
                               uint64_t tick_hz) {
  uint64_t ticks = 11;
  if (parse_thread_schedstat(input.c_str(), tick_hz, ticks)) {
    std::cerr << "unexpectedly parsed invalid /proc schedstat case: " << label
              << '\n';
    std::abort();
  }
}

}  // namespace

int main() {
  struct ValidCase {
    const char* label;
    std::string line;
    uint64_t start;
    uint64_t ticks;
  };
  const std::vector<ValidCase> valid_cases = {
      {"comm containing nested closing parentheses",
       make_stat_line("worker (nested) name)", "17", "23", "901"), 901, 40},
      {"zero CPU time still has a valid start time",
       make_stat_line("zero CPU", "0", "0", "902"), 902, 0},
      {"maximum user ticks do not overflow when system ticks are zero",
       make_stat_line("maximum ticks", "18446744073709551615", "0", "903"),
       903, std::numeric_limits<uint64_t>::max()},
      {"the exact maximum combined tick count is accepted",
       make_stat_line("maximum sum", "18446744073709551614", "1", "904"),
       904, std::numeric_limits<uint64_t>::max()},
  };
  for (const auto& test_case : valid_cases) {
    expect_counter(test_case.line, test_case.start, test_case.ticks);
  }

  ThreadCpuCounter output{902, 0};
  const std::vector<std::pair<const char*, std::string>> invalid_cases = {
      {"negative user ticks", make_stat_line("bad", "-1", "3", "903")},
      {"trailing text in a numeric field", make_stat_line("bad", "3x", "3", "903")},
      {"user tick field overflows uint64", make_stat_line("bad", "18446744073709551616", "0", "903")},
      {"combined user and system ticks overflow",
       make_stat_line("bad", "18446744073709551615", "1", "903")},
      {"zero start time cannot identify a thread generation",
       make_stat_line("bad", "0", "0", "0")},
      {"stat record ends before required fields", "123 (truncated) S 0"},
      {"record has no command field", "missing comm"},
      {"record has no closing command delimiter", "123 (unterminated S 0 0 0"},
  };
  for (const auto& test_case : invalid_cases) {
    expect_rejected_without_mutation(test_case.first, test_case.second, output);
  }

  // A reused numeric TID with a new start time is a different task lifetime.
  expect_counter(make_stat_line("reused tid", "0", "1", "999"), 999, 1);

  struct ValidSchedstatCase {
    const char* label;
    std::string line;
    uint64_t tick_hz;
    uint64_t ticks;
  };
  const std::vector<ValidSchedstatCase> valid_schedstat_cases = {
      {"nanoseconds are converted to whole clock ticks", "1234567890 4 5", 100,
       123},
      {"a valid sub-tick runtime retains zero", "9999999 4 5", 100, 0},
      {"maximum runtime converts without overflow at the maximum supported rate",
       "18446744073709551615 0 0", 1000000000,
       std::numeric_limits<uint64_t>::max()},
  };
  for (const auto& test_case : valid_schedstat_cases) {
    expect_schedstat(test_case.line, test_case.tick_hz, test_case.ticks);
  }

  const std::vector<std::pair<const char*, std::string>> invalid_schedstat_cases = {
      {"empty input", ""},
      {"first field must be delimited by a space", "123"},
      {"tab is not the required field delimiter", "123\t4 5"},
      {"negative runtime is not unsigned", "-1 4 5"},
      {"trailing text in the runtime field", "12x 4 5"},
      {"runtime field overflows uint64", "18446744073709551616 4 5"},
  };
  for (const auto& test_case : invalid_schedstat_cases) {
    expect_rejected_schedstat(test_case.first, test_case.second, 100);
  }
  expect_rejected_schedstat("zero tick frequency", "123 4 5", 0);
  expect_rejected_schedstat("tick frequency exceeds the safe conversion boundary",
                            "1 4 5", 1000000001);
}
