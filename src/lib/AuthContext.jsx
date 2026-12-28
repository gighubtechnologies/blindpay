import {
  createContext,
  useState,
  useContext,
  useEffect,
} from "react";

import { supabase } from "@/lib/supabaseClient";

/**
 * @typedef {import("@supabase/supabase-js").User} SupabaseUser
 * @typedef {import("@supabase/supabase-js").Session} SupabaseSession
 * @typedef {SupabaseUser & { role: string, full_name?: string }} AppUser
 */

/**
 * @typedef {Object} AuthContextValue
 * @property {AppUser | null} user
 * @property {string} role
 * @property {boolean} isAuthenticated
 * @property {boolean} isLoadingAuth
 * @property {string | null} authError
 * @property {(email: string, password: string) => Promise<{success: true, user: SupabaseUser, session: SupabaseSession | null}>} login
 * @property {(fullName: string, email: string, password: string) => Promise<{success: true, user: SupabaseUser, session: SupabaseSession | null, needsEmailConfirmation: boolean}>} signup
 * @property {() => Promise<void>} logout
 */

const AuthContext = createContext(
  /** @type {AuthContextValue | null} */ (null)
);

/**
 * @param {{ children: import("react").ReactNode }} props
 */
export const AuthProvider = ({ children }) => {
  const [user, setUser] = useState(
    /** @type {AppUser | null} */ (null)
  );

  const [role, setRole] = useState("customer");
  const [isAuthenticated, setIsAuthenticated] = useState(false);
  const [isLoadingAuth, setIsLoadingAuth] = useState(true);
  const [authError, setAuthError] = useState(
    /** @type {string | null} */ (null)
  );

  useEffect(() => {
    let mounted = true;
    let profileLoadVersion = 0;

    /**
     * Apply an authentication session and load its database profile.
     * The profiles table is the source of truth for application roles.
     *
     * @param {SupabaseUser | null} authUser
     */
    const applySessionUser = async (authUser) => {
      const requestVersion = ++profileLoadVersion;

      if (!authUser) {
        if (mounted) {
          setUser(null);
          setRole("customer");
          setIsAuthenticated(false);
          setAuthError(null);
          setIsLoadingAuth(false);
        }
        return;
      }

      if (!mounted) return;

      setIsLoadingAuth(true);
      setRole("customer");
      setIsAuthenticated(false);

      try {
        const { data: profile, error } = await supabase
          .from("profiles")
          .select("role, full_name")
          .eq("id", authUser.id)
          .maybeSingle();

        if (!mounted || requestVersion !== profileLoadVersion) {
          return;
        }

        if (error) {
          console.error("Profile Load Error:", error);
        }

        // Never grant admin access based on client metadata.
        const appRole = profile?.role ?? "customer";

        setRole(appRole);
        setUser({
          ...authUser,
          role: appRole,
          full_name:
            profile?.full_name ??
            authUser.user_metadata?.full_name ??
            "",
        });

        setIsAuthenticated(true);
        setAuthError(null);
      } catch (err) {
        if (!mounted || requestVersion !== profileLoadVersion) {
          return;
        }

        console.error("Profile Load Exception:", err);

        setRole("customer");
        setUser({
          ...authUser,
          role: "customer",
          full_name: authUser.user_metadata?.full_name ?? "",
        });

        setIsAuthenticated(true);
        setAuthError(
          err instanceof Error
            ? err.message
            : "Unable to load user profile"
        );
      } finally {
        if (mounted && requestVersion === profileLoadVersion) {
          setIsLoadingAuth(false);
        }
      }
    };

    /**
     * Initialize the current Supabase session.
     */
    const initializeAuth = async () => {
      try {
        const {
          data: { session },
          error,
        } = await supabase.auth.getSession();

        if (error) {
          throw error;
        }

        if (mounted) {
          await applySessionUser(session?.user ?? null);
        }
      } catch (err) {
        console.error("Auth Initialization Error:", err);

        if (mounted) {
          setUser(null);
          setRole("customer");
          setIsAuthenticated(false);
          setAuthError(
            err instanceof Error
              ? err.message
              : "Authentication failed"
          );
          setIsLoadingAuth(false);
        }
      }
    };

    initializeAuth();

    /**
     * Defer profile queries until after the Supabase auth callback returns.
     */
    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange((event, session) => {
      console.log("Auth State Changed:", event);

      if (!mounted) return;

      profileLoadVersion++;
      setAuthError(null);

      if (!session?.user) {
        void applySessionUser(null);
        return;
      }

      setIsLoadingAuth(true);

      setTimeout(() => {
        if (mounted) {
          void applySessionUser(session.user);
        }
      }, 0);
    });

    return () => {
      mounted = false;
      profileLoadVersion++;
      subscription.unsubscribe();
    };
  }, []);

  /**
   * Sign in an existing BlindPay user.
   *
   * @param {string} email
   * @param {string} password
   */
  const login = async (email, password) => {
    try {
      setIsLoadingAuth(true);
      setAuthError(null);

      const cleanEmail = email.trim().toLowerCase();

      const { data, error } = await supabase.auth.signInWithPassword({
        email: cleanEmail,
        password,
      });

      if (error) {
        throw new Error(error.message);
      }

      if (!data?.user) {
        throw new Error("Unable to sign in. Please try again.");
      }

      return {
        success: true,
        user: data.user,
        session: data.session,
      };
    } catch (err) {
      const message =
        err instanceof Error ? err.message : "Login failed";

      setAuthError(message);
      throw new Error(message);
    }
  };

  /**
   * Create a new BlindPay account.
   *
   * @param {string} fullName
   * @param {string} email
   * @param {string} password
   */
  const signup = async (fullName, email, password) => {
    try {
      setIsLoadingAuth(true);
      setAuthError(null);

      const { data, error } = await supabase.auth.signUp({
        email: email.trim().toLowerCase(),
        password,
        options: {
          data: {
            full_name: fullName.trim(),
          },
        },
      });

      if (error) {
        throw new Error(error.message);
      }

      if (!data?.user) {
        throw new Error("Unable to create your account. Please try again.");
      }

      return {
        success: true,
        user: data.user,
        session: data.session,
        needsEmailConfirmation: !data.session,
      };
    } catch (err) {
      const message =
        err instanceof Error
          ? err.message
          : "Unable to create your account.";

      setAuthError(message);
      throw new Error(message);
    } finally {
      setIsLoadingAuth(false);
    }
  };

  /**
   * Sign out the current BlindPay user.
   */
  const logout = async () => {
    try {
      setIsLoadingAuth(true);
      setAuthError(null);

      const { error } = await supabase.auth.signOut();

      if (error) {
        throw new Error(error.message);
      }

      setUser(null);
      setRole("customer");
      setIsAuthenticated(false);
      setAuthError(null);
    } catch (err) {
      const message =
        err instanceof Error ? err.message : "Logout failed";

      setAuthError(message);
      throw new Error(message);
    } finally {
      setIsLoadingAuth(false);
    }
  };

  const contextValue = {
    user,
    role,
    isAuthenticated,
    isLoadingAuth,
    authError,
    login,
    signup,
    logout,
  };

  return (
    <AuthContext.Provider value={contextValue}>
      {children}
    </AuthContext.Provider>
  );
};

/**
 * @returns {AuthContextValue}
 */
export const useAuth = () => {
  const context = useContext(AuthContext);

  if (!context) {
    throw new Error("useAuth must be used inside an AuthProvider");
  }

  return context;
};
