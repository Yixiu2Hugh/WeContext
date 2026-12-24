import Foundation
import ImporterChecks

let results = ImporterChecks.run()
for check in results {
    print((check.passed ? "PASS " : "FAIL ") + check.name)
}
let passed = results.filter(\.passed).count
print("passed=\(passed) failed=\(results.count - passed)")
if passed != results.count || passed == 0 { exit(1) }
