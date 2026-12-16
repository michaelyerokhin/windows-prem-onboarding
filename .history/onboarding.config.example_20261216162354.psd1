# Settings for the onboarding scripts.
#
# On the server, copy this file to onboarding.config.psd1 (same folder as the
# scripts) and fill in your values. onboarding.config.psd1 is ignored by Git,
# so server-specific settings never end up in the repository.

@{
    # The OU new user accounts are created in
    UserOU    = 'OU=LabUsers,DC=lab,DC=local'

    # The share that holds home folders: \\<file server name>\Home$
    HomeRoot  = '\\WIN-EI1NUTN71MK\Home$'

    # The drive letter home folders are mapped to at sign-in
    HomeDrive = 'H:'
}
