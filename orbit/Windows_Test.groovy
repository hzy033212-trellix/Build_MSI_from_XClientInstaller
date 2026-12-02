#!Groovy
def buildProfile = new org.mcafee.orbitbuild()

env.BUILDVERSION = '50.4.0'
env.DEBUGLEVEL = '4'
env.SKIPECM = true

library(
    identifier: 'UEDRBuildLib@main',
    retriever: modernSCM(
        $class: 'GitSCMSource',
        credentialsId: 'git_trellix_cred',
        id: '8856466c-6306-4ca2-aa7f-71598f66b389',
        remote: 'https://github.trellix.com/unified-agent/UEDRBuildLib.git',
    )
)

properties(
    [
        parameters([
            string(defaultValue         : 'latest',
                    description         : 'Orbit XClient installer build to make the fake-MA MSI from, e.g. 50.4.0.292. latest: the highest 50.4.0 build with an msi on Artifactory.',
                    name                : 'SOURCE_VERSION'),
            string(defaultValue         : 'main',
                    description         : 'Branch or commit of github.trellix.com/zhengyu-huang/ma-sdk-fake to build the fake MA SDK from',
                    name                : 'MA_SDK_FAKE_REF'),
            choice(choices              : ['Both', 'Enterprise'],
                    description         : 'Test signatures on the fake mxAgent.dll. Both: Trellix Test Enterprise + Test PPL (as XClient\'s own dev signing; passes on Windows 10/11). Enterprise: Test Enterprise only (for Windows Server 2016, where XClient\'s binary trust check fails with Both).',
                    name                : 'MXAGENT_SIGNATURES'),
            string(defaultValue         : 'artifactory_trellix_cred',
                    description         : 'Jenkins username/password credential for artifactory.trellix.com (finds and downloads the Orbit msi and its build logs)',
                    name                : 'ARTIFACTORY_CRED_ID'),
            booleanParam(defaultValue   : false,
                    description         : 'Before the build, run orbit/agent_probe.ps1: a read-only report of whether this agent could run xclient_win_razor itself (admin, session, OS, test roots, security software, disk, network). Shipped as agent_probe.txt in the zip.',
                    name                : 'RUN_AGENT_PROBE'),
            booleanParam(defaultValue   : false,
                    description         : 'After the build, run the vendored xclient_win_razor tests on the fake-MA MSI on this agent (orbit/run_xclient_tests.ps1; the agent image\'s Trellix Agent is left alone: -IgnoreMA). Adds about 75 minutes. Test failures make the build UNSTABLE; the MSI is uploaded either way, with test_logs/ in the zip.',
                    name                : 'RUN_TESTS'),
            string(defaultValue         : 'tests',
                    description         : 'With RUN_TESTS: pytest selection (comma-separated), e.g. tests/test_ioc_alerts/test_ioc_process.py for a quick check. Default: all tests.',
                    name                : 'TESTS'),
            string(defaultValue         : '',
                    description         : 'Enter an email to receive a notification if there is a failure',
                    name                : 'SEND_EMAIL'),
            string(defaultValue         : '',
                    description         : 'Build Comment (250 char limit): \n e.g. the reason for the build',
                    name                : 'BUILD_COMMENT'),
        ])
    ]
)

buildnode('w2k16-unifiedendpoint-orbit')  {
    // Make Orbit global variables available
    global()

    parseVersion(env.BUILDVERSION)
	env.BUILD_NUMBER_VERSION = env.ORBIT_BUILD_NUMBER_ONLY

    def List ENV_VARS = []
    ENV_VARS.add('JAVA_HOME=E:\\Tools\\openjdk1.8.0_152')
    ENV_VARS.add('VCINSTALLDIR=C:\\Program Files\\Microsoft Visual Studio\\2022\\Professional\\VC')
    ENV_VARS.add('EPO_PATH=E:\\Tools\\eposign46')
    ENV_VARS.add('VC_PATH=C:\\Program Files\\Microsoft Visual Studio\\2022\\Professional\\VC')
    ENV_VARS.add('HTTP_PROXY=http://proxy.ess.gslb.entsec.com:9090')
    ENV_VARS.add('HTTPS_PROXY=http://proxy.ess.gslb.entsec.com:9090')
    ENV_VARS.add('https_proxy=http://proxy.ess.gslb.entsec.com:9090')
    ENV_VARS.add('http_proxy=http://proxy.ess.gslb.entsec.com:9090')
    env.PATH = env.PATH + ';C:\\Program Files\\Microsoft Visual Studio\\2022\\Professional\\Common7\\IDE;'
    env.PATH = env.PATH + ';C:\\Tools\\Nuget\\7.0.1.1;'

    env.SOURCE_DIR          = env.WORKSPACE + '\\source'
    env.BUILD_DIR           = env.WORKSPACE + '\\build'
    env.INSTALL_DIR         = env.BUILD_DIR + '\\install'
    env.CONANFILE_DIR       = env.SOURCE_DIR

    // Conan-specific variables
    env.CONAN_EXE           = 'C:\\uvenv\\Scripts\\conan.exe'
    env.CONAN_CHANNEL       = 'production'
    env.CONAN_REMOTE        = 'unified-conan-dev-local'
    env.BUILD_TYPE          = "RelWithDebInfo"
    env.PROFILE_STRING      = "Windows-x64-${env.BUILD_TYPE}"
    env.USER_CHANNEL_STRING = "${params.CONAN_USER_NAME}/${env.CONAN_CHANNEL}"
    env.GITHUB_CONTEXT      = "Build_MSI_from_XClientInstaller ${env.PROFILE_STRING} Build"

	prebuild {
	    log.info('INFO: Checkout source code')
        buildProfile.addGIT(
            [
                instance : 'shared',
                project  : "/hzy033212-trellix/Build_MSI_from_XClientInstaller",
                branch   : env.BRANCH_NAME,
                target   : 'source'
            ]
        )
        
	    // Set up Conan login to get packages
		withEnv(ENV_VARS)
        {
            log.info('INFO: Logging into Artifactory and installing Conan profiles')
            if (conanSetup()) {
                error('Failed to set up Conan!')
            }
        }
	}
	
	compile {
	    // Fake-MA MSI: the Orbit installer build's own msi with only mxAgent.dll replaced by one built
	    // against the fake MA SDK, at the XClient commit that build was made from (build_fakema_latest.ps1).
	    // It installs and runs without Trellix Agent; every other file is the Orbit build's.
	    String outDir = "${env.SOURCE_DIR}\\build\\RelWithDebInfo-fakema\\output"
	    dir(env.SOURCE_DIR) {
	        String version = params.SOURCE_VERSION?.trim() ?: 'latest'
	        String fakeRef = params.MA_SDK_FAKE_REF?.trim() ?: 'main'
	        if (params.RUN_AGENT_PROBE) {
	            // Read-only; never fails the job.
	            withCredentials([usernamePassword(credentialsId: 'git_trellix_cred',
	                                              usernameVariable: 'GH_USER', passwordVariable: 'GH_TOKEN')]) {
	                withEnv(ENV_VARS) {
	                    bat(returnStatus: true, script: "powershell -NoProfile -ExecutionPolicy Bypass -File orbit\\agent_probe.ps1 -Out \"${outDir}\\agent_probe.txt\"")
	                }
	            }
	        }
	        try {
	            withCredentials([usernamePassword(credentialsId: params.ARTIFACTORY_CRED_ID,
	                                              usernameVariable: 'ARTIFACTORY_USER', passwordVariable: 'ARTIFACTORY_TOKEN'),
	                             usernamePassword(credentialsId: 'git_trellix_cred',
	                                              usernameVariable: 'GH_USER', passwordVariable: 'GH_TOKEN')]) {
	                withEnv(ENV_VARS) {
	                    // E:\fm: the XClient build needs a short path (MAX_PATH)
	                    bat("build_fakema_latest.cmd -Version ${version} -MaSdkFakeRef ${fakeRef} -MxAgentSignatures ${params.MXAGENT_SIGNATURES ?: 'Both'} -WorkDir E:\\fm -OutDir \"${outDir}\"")
	                }
	            }
	        } finally {
	            // Ship the fake-MA build logs with the outputs, also when it failed (ziputils takes a single input path).
	            bat(returnStatus: true, script: "if exist fakema\\build\\logs xcopy /E /I /Y /Q fakema\\build\\logs \"${outDir}\\logs\"")
	        }

	        if (params.RUN_TESTS) {
	            // The vendored xclient_win_razor tests on the MSI just built, on this agent. Test failures
	            // make the build UNSTABLE, not FAILED: the MSI is still uploaded, with test_logs/ in the zip.
	            String tests = params.TESTS?.trim() ?: 'tests'
	            withCredentials([usernamePassword(credentialsId: params.ARTIFACTORY_CRED_ID,
	                                              usernameVariable: 'ARTIFACTORY_USER', passwordVariable: 'ARTIFACTORY_TOKEN'),
	                             usernamePassword(credentialsId: 'git_trellix_cred',
	                                              usernameVariable: 'GH_USER', passwordVariable: 'GH_TOKEN')]) {
	                withEnv(ENV_VARS + ['NWR_ROOT=E:\\nwr']) {
	                    int rc = bat(returnStatus: true, script: "set \"XCLIENT_GITHUB_TOKEN=%GH_TOKEN%\" && powershell -NoProfile -ExecutionPolicy Bypass -File orbit\\run_xclient_tests.ps1 -OutDir \"${outDir}\" -Tests \"${tests}\" -Label orbit_${env.ORBIT_BUILD_NUMBER_ONLY}")
	                    if (rc != 0) {
	                        unstable("xclient_win_razor tests: run_xclient_tests.ps1 exit code ${rc} (2 = tests not started); see test_logs/ in the zip")
	                    }
	                }
	            }
	            try {
	                junit(allowEmptyResults: true, testResults: 'build/RelWithDebInfo-fakema/output/test_logs/junit.xml')
	            } catch (err) {
	                log.info("INFO: junit report not published: ${err}")
	            }
	        }
	    }

		// Zip all output and upload to Artifactory
		String zip = "XCLIENT_WIN_TEST_${env.BUILDVERSION}.${env.ORBIT_BUILD_NUMBER_ONLY}.zip"
		try {
			dir("${env.SOURCE_DIR}/build") {
				ziputils.createZip([
					fileName : zip,
					input: "${env.SOURCE_DIR}/build/RelWithDebInfo-fakema/output/*"  // fake-MA msi + sha256, source.json, compare summary, logs
				])
				buildProfile.stashForUpload([includes : zip])
			}
		}
		catch (err) {
			log.error('ERROR: Failed to stash files for upload')
			error('Failed to stash files for upload')
		}
	}
	
	delivery {
	    // Upload stashed artifacts to Artifactory
        buildProfile.uploadToArtifactory()
        // Publish job info in Artifactory & update Radar
        buildProfile.publishBuildInfo()
	}
}