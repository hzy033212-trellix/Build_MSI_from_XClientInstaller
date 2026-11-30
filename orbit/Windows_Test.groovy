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
            string(defaultValue         : 'src\\XClientInstaller',
                    description         : 'Path to XClient Installer source tree',
                    name                : 'INSTALLER_SRC_PATH'),
            string(defaultValue         : 'develop',
                    description         : 'Branch of XClient Installer to clone',
                    name                : 'INSTALLER_BRANCH'),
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
	    // TEMPORARY access check for the planned fake-MA build: can the job's github.trellix.com
	    // credentials read ma-sdk-fake and XClient? Never fails the build.
	    //   ssh   : ghe_trellix_ssh, the key buildProfile.addGIT(instance: 'trellix') uses for XClientInstaller
	    //   token : git_trellix_cred, sent as an HTTP header (a user name with '@' breaks user:token@ URLs)
	    List accessRepos = ['zhengyu-huang/ma-sdk-fake', 'peter-villadsen/ma-sdk-fake', 'unified-agent/XClient']
	    try {
	        withCredentials([sshUserPrivateKey(credentialsId: 'ghe_trellix_ssh', keyFileVariable: 'GH_KEY')]) {
	            for (String repo in accessRepos) {
	                int rc = bat(returnStatus: true, script: '@set "GIT_SSH_COMMAND=ssh -i "%GH_KEY:\\=/%" -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null" & git ls-remote git@github.trellix.com:' + repo + '.git HEAD')
	                echo "ACCESS CHECK RESULT ssh ${repo}: ${rc == 0 ? 'READABLE' : 'NOT READABLE (exit ' + rc + ')'}"
	            }
	        }
	    } catch (err) {
	        echo "ACCESS CHECK RESULT ssh: could not use ghe_trellix_ssh as an SSH key: ${err}"
	    }
	    try {
	        withCredentials([usernamePassword(credentialsId: 'git_trellix_cred',
	                                          usernameVariable: 'GH_USER', passwordVariable: 'GH_TOKEN')]) {
	            for (String repo in accessRepos) {
	                int rc = bat(returnStatus: true, script: '@powershell -NoProfile -Command "$b = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes($env:GH_USER + \':\' + $env:GH_TOKEN)); git -c credential.helper= -c (\'http.extraHeader=Authorization: Basic \' + $b) ls-remote https://github.trellix.com/' + repo + '.git HEAD; exit $LASTEXITCODE"')
	                echo "ACCESS CHECK RESULT token ${repo}: ${rc == 0 ? 'READABLE' : 'NOT READABLE (exit ' + rc + ')'}"
	            }
	        }
	    } catch (err) {
	        echo "ACCESS CHECK RESULT token: could not use git_trellix_cred as username/password: ${err}"
	    }

	    log.info('INFO: Checkout source code')
        buildProfile.addGIT(
            [
                instance : 'shared',
                project  : "/hzy033212-trellix/Build_MSI_from_XClientInstaller",
                branch   : env.BRANCH_NAME,
                target   : 'source'
            ]
        )
        
	    // Clone source for XClient Installer as well
        buildProfile.addGIT(
            [
                instance : 'trellix',
                project  : "/unified-agent/XClientInstaller",
                branch   : params.INSTALLER_BRANCH,
                target   : "source/${params.INSTALLER_SRC_PATH}"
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
	    // Run script from repo
	    dir(env.SOURCE_DIR) {
		    // Build number 9000 + this job's number: it must never match a real Orbit installer
		    // build (XClientInstaller-local/WIN_<ver>/b<n>), which xclient_win_razor looks up by version.
		    int msiBuildNumber = 9000 + env.ORBIT_BUILD_NUMBER_ONLY.toInteger()
		    bat("build_msi.cmd -Clean -SourcePath ${params.INSTALLER_SRC_PATH} -BuildNumber ${msiBuildNumber}")
		    // Ship the build logs with the outputs (ziputils takes a single input path).
		    bat('xcopy /E /I /Y /Q build\\RelWithDebInfo\\logs build\\RelWithDebInfo\\output\\logs')
	    }
	    
		// Zip all output and upload to Artifactory
		String zip = "XCLIENT_WIN_TEST_${env.BUILDVERSION}.${env.ORBIT_BUILD_NUMBER_ONLY}.zip"
		try {
			dir("${env.SOURCE_DIR}/build") {
				ziputils.createZip([
					fileName : zip,
					input: "${env.SOURCE_DIR}/build/RelWithDebInfo/output/*"  // MSI, sha256, ePO files, logs (~80 MB, not the 8 GB build tree)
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