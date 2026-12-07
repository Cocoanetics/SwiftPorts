import ArgumentParser
import ShellKit
import Foundation
import ForgeKit
import GitLab

struct CiTrigger: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "trigger",
        abstract: "Trigger a manual CI/CD job.",
        discussion: "You can trigger only jobs with manual status."
    )

    @Option(name: [.customShort("R"), .long],
            help: "Repository as OWNER/REPO or GROUP/NAMESPACE/REPO.")
    var repo: RepositoryReference?

    @Argument(help: "Job ID (number) or job name (matched within the pipeline).")
    var job: String

    @Option(name: [.customShort("b"), .long],
            help: "The branch to search for the job. Defaults to the current branch.")
    var branch: String?

    @Option(name: [.customShort("p"), .long],
            help: "The pipeline ID to search for the job.")
    var pipelineId: Int?

    func run() async throws {
        let target = try await CommandContext.resolveRepo(flag: repo)
        let client = try await CommandContext.apiClient(host: target.host)

        let jobID: Int
        do {
            jobID = try await resolveJobID(repo: target, client: client)
        } catch {
            Shell.current.stderr.write(Data("invalid job ID: \(job)\n".utf8))
            throw error
        }

        let played = try await client.playJob(project: target, jobID: jobID)
        Shell.print("Triggered job (ID: \(played.id)), status: \(played.status.rawValue), "
            + "ref: \(played.ref ?? ""), weburl: \(played.webUrl.absoluteString)")
    }

    /// A numeric argument is used as the job ID directly; otherwise the
    /// job is looked up by name in `--pipeline-id`, or the branch's
    /// pipeline (with the merge-request fallback) — as upstream
    /// `ciutils.GetJobId`.
    private func resolveJobID(repo: RepositoryReference, client: APIClient) async throws -> Int {
        if let id = Int(job) { return id }
        let pipeline: Int
        if let pipelineId {
            pipeline = pipelineId
        } else {
            let ref = await CiSupport.branchOrDefault(
                branch, repo: repo, client: client, gitClient: CommandContext.gitClient())
            do {
                pipeline = try await CiSupport.pipelineWithFallback(
                    repo: repo, client: client, branch: ref).id
            } catch {
                throw CiSupportError.pipelineLookup(
                    "get pipeline: failed to get pipeline for branch \(ref): \(error.localizedDescription)")
            }
        }
        let jobs: [Job] = try await client.paginate(
            "projects/\(repo.encodedPath)/pipelines/\(pipeline)/jobs",
            query: [URLQueryItem(name: "per_page", value: "20")])
        guard !jobs.isEmpty else {
            throw CiSupportError.pipelineHasNoJobs(pipelineId: pipeline)
        }
        guard let match = jobs.first(where: { $0.name == job }) else {
            throw CiSupportError.pipelineHasNoJobNamed(job, pipelineId: pipeline)
        }
        return match.id
    }
}
